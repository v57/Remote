#if os(macOS)
import Foundation
import RemoteCore
import RemoteInspect

/// Commands remote-cli runs on its own side, over pictures the host's jobs returned: comparing them, measuring a
/// screen, screenshot tests against saved baselines, and the same screen under several settings.
enum LocalCommand: Sendable {
  /// `compare <a> <b>`: each a PNG, a capture's `capture.json` (or its sheet), `baseline:<name>`, `last` (the
  /// latest shot or capture this run) or `now` (a shot taken now).
  case compare(a: String, b: String, options: CompareOptions)
  case measure(source: String, only: [String])
  case baselineSave(name: String, shot: String)
  case baselineCheck(name: String, options: CompareOptions)
  case baselineList
  /// `variants sizes 375x700 768x900`: the window resized to each; `variants appearance <app>` and
  /// `variants locale <app> en de`: the app relaunched with each setting. One sheet, differences against the first.
  case variants(Variants, shot: String)

  enum Variants: Sendable {
    case sizes([String])
    case appearance(app: String)
    case locale(app: String, [String])
  }

  struct CompareOptions: Sendable {
    var tolerance = 0.05
    var ignore: [Rect] = []
    var view = Compare.View.pairs
  }

  static let verbs: Set<String> = ["compare", "measure", "baseline", "variants"]

  init(parsing line: String) throws(Failure) {
    let tokens: [Token]
    do throws(InspectError) { tokens = try Token.split(line) } catch { throw Failure(error.message) }
    let words = tokens.map(\.text)
    guard let verb = words.first?.lowercased() else { throw Failure("empty command") }
    func options(from i: Int) throws(Failure) -> CompareOptions {
      var o = CompareOptions()
      var i = i
      while i < words.count {
        switch words[i].lowercased() {
        case "tolerance":
          guard i + 1 < words.count, let v = Double(words[i + 1]), v >= 0, v <= 1 else {
            throw Failure("tolerance takes 0...1 (default 0.05)")
          }
          o.tolerance = v
          i += 2
        case "ignore":
          guard i + 4 < words.count, let x = Int(words[i + 1]), let y = Int(words[i + 2]), let w = Int(words[i + 3]),
            let h = Int(words[i + 4])
          else { throw Failure("ignore takes x y w h in pixels of the pictures") }
          o.ignore.append(Rect(x: x, y: y, width: w, height: h))
          i += 5
        case "view":
          guard i + 1 < words.count, let v = Compare.View(rawValue: words[i + 1].lowercased()) else {
            throw Failure("view takes pairs, diff, onion or split")
          }
          o.view = v
          i += 2
        default:
          throw Failure("unknown compare option \(words[i])")
        }
      }
      return o
    }
    /// The rest of the line as `shot` options, checked now.
    func shot(from i: Int) throws(Failure) -> String {
      // Baselines, measuring and variants compare pixels: full resolution unless asked otherwise.
      let given = tokens[i...].map(\.written)
      let full = given.contains("scale") || given.contains("max") ? [] : ["scale", "1"]
      let line = (["shot"] + given + full + ["elements"]).joined(separator: " ")
      do throws(InspectError) { _ = try Job.parse(line) } catch { throw Failure(error.message) }
      return line
    }
    switch verb {
    case "compare":
      guard words.count >= 3 else { throw Failure("usage: compare <a> <b> [tolerance t] [ignore x y w h] [view pairs|diff|onion|split]") }
      self = .compare(a: words[1], b: words[2], options: try options(from: 3))
    case "measure":
      var source = "now"
      var only: [String] = []
      var i = 1
      if i < tokens.count, !tokens[i].quoted, words[i].lowercased() != "only" {
        source = words[i]
        i += 1
      }
      if i < words.count, words[i].lowercased() == "only" { only = Array(words[(i + 1)...]) }
      self = .measure(source: source, only: only)
    case "baseline":
      guard words.count >= 2 else { throw Failure("usage: baseline save|check <name> [...] | baseline list") }
      switch words[1].lowercased() {
      case "list": self = .baselineList
      case "save":
        guard words.count >= 3, Self.validName(words[2]) else { throw Failure("usage: baseline save <name> [shot options]") }
        self = .baselineSave(name: words[2], shot: try shot(from: 3))
      case "check":
        guard words.count >= 3, Self.validName(words[2]) else { throw Failure("usage: baseline check <name> [tolerance t] [ignore x y w h]") }
        self = .baselineCheck(name: words[2], options: try options(from: 3))
      default: throw Failure("baseline takes save, check or list")
      }
    case "variants":
      guard words.count >= 3 else {
        throw Failure("usage: variants sizes <WxH> ... | variants appearance <app> | variants locale <app> <lang> ...")
      }
      var i = 2
      let kind: Variants
      switch words[1].lowercased() {
      case "sizes":
        var sizes: [String] = []
        while i < words.count, words[i].lowercased().contains("x"), words[i].first?.isNumber == true {
          sizes.append(words[i])
          i += 1
        }
        guard sizes.count >= 2 else { throw Failure("variants sizes needs at least two sizes like 375x700") }
        kind = .sizes(sizes)
      case "appearance":
        kind = .appearance(app: words[2])
        i = 3
      case "locale":
        var langs: [String] = []
        i = 3
        while i < words.count, words[i].count <= 7, words[i].allSatisfy({ $0.isLetter || $0 == "-" || $0 == "_" }),
          !["region", "scale", "max", "grid"].contains(words[i].lowercased())
        {
          langs.append(words[i])
          i += 1
        }
        guard words.count >= 3, langs.count >= 2 else { throw Failure("variants locale <app> needs two languages or more") }
        kind = .locale(app: words[2], langs)
      default: throw Failure("variants takes sizes, appearance or locale")
      }
      self = .variants(kind, shot: try shot(from: i))
    default:
      throw Failure("unknown command \(verb)")
    }
  }

  static func validName(_ s: String) -> Bool {
    !s.isEmpty && s.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "." } && !s.hasPrefix(".")
  }
}

/// A picture with what came with it: its elements (`shot … elements`) or, for a capture, its summary and frames.
struct Loaded {
  var picture: Bitmap?
  var snapshot: Snapshot?
  var capture: CaptureSummary?
  var frames: [Bitmap]?
  var name: String
}

extension Session {
  var baselineDirectory: URL {
    URL(fileURLWithPath: ProcessInfo.processInfo.environment["REMOTE_BASELINES"] ?? ".remote/baselines")
  }

  func run(_ command: LocalCommand, to path: String?) throws(Failure) {
    switch command {
    case .compare(let a, let b, let options):
      let left = try load(a)
      let right = try load(b)
      try compare(left, right, options: options, to: path)

    case .measure(let source, let only):
      let loaded = try load(source)
      guard let picture = loaded.picture, let snapshot = loaded.snapshot else {
        throw Failure("measure needs a shot with its elements (shot … elements, or now)")
      }
      for line in Measure.run(picture: picture, snapshot: snapshot, only: only) { emit(line) }

    case .baselineList:
      let names = ((try? FileManager.default.contentsOfDirectory(atPath: baselineDirectory.path)) ?? [])
        .filter { $0.hasSuffix(".png") }.map { String($0.dropLast(4)) }.sorted()
      emit("ok baselines \(names.count) in \(baselineDirectory.path)")
      for name in names {
        let shot = (try? String(contentsOf: baselineDirectory.appendingPathComponent(name + ".shot"), encoding: .utf8)) ?? ""
        emit("baseline \(name): \(shot.trimmingCharacters(in: .whitespacesAndNewlines))")
      }

    case .baselineSave(let name, let shot):
      let dir = baselineDirectory
      let png = dir.appendingPathComponent(name + ".png")
      _ = try runJob(shot, try parse(shot), to: png.path)
      do {
        try shot.write(to: dir.appendingPathComponent(name + ".shot"), atomically: true, encoding: .utf8)
      } catch {
        throw Failure("could not save \(name).shot: \(error.localizedDescription)")
      }
      emit("ok baseline save \(name) in \(dir.path)")

    case .baselineCheck(let name, let options):
      let dir = baselineDirectory
      guard let shot = try? String(contentsOf: dir.appendingPathComponent(name + ".shot"), encoding: .utf8) else {
        throw Failure("no baseline \(name) in \(dir.path) (baseline save \(name) first)")
      }
      let baseline = try load("baseline:" + name)
      let files = try runJob(shot, try parse(shot), to: nil)
      let now = try load(files[0].path)
      let changed = try compare(baseline, now, options: options, to: path)
      if changed { throw Failure("baseline \(name) changed") }
      emit("ok baseline check \(name): unchanged")

    case .variants(let kind, let shot):
      try variants(kind, shot: shot, to: path)
    }
  }

  private func parse(_ line: String) throws(Failure) -> Job {
    do throws(InspectError) { return try Job.parse(line) } catch { throw Failure(error.message) }
  }

  /// Compares and writes the image; returns whether anything changed.
  @discardableResult
  private func compare(_ a: Loaded, _ b: Loaded, options: LocalCommand.CompareOptions, to path: String?) throws(Failure)
    -> Bool
  {
    let lines: [String]
    let image: Bitmap
    let changed: Bool
    if let ca = a.capture, let cb = b.capture {
      (lines, image) = Compare.captures(ca, cb, framesA: a.frames, framesB: b.frames, names: (a.name, b.name))
      changed = true
    } else {
      guard let pa = a.picture, let pb = b.picture else { throw Failure("compare needs two pictures or two captures") }
      var o = Compare.Options()
      o.tolerance = options.tolerance
      o.ignore = options.ignore
      o.view = options.view
      let result = Compare.stills(
        Compare.Side(picture: pa, snapshot: a.snapshot, name: a.name), Compare.Side(picture: pb, snapshot: b.snapshot, name: b.name),
        options: o)
      (lines, image, changed) = (result.lines, result.image, result.changed)
    }
    for line in lines { emit(line) }
    let url = try writeLocal(PNG.encode(image), name: "compare.png", to: path)
    emit("file \(url.path)")
    return changed
  }

  /// A local result's file: `path`, or the next number in the out directory.
  func writeLocal(_ data: Data, name: String, to path: String?) throws(Failure) -> URL {
    let url = path.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
      ?? outDirectory.appendingPathComponent(String(format: "%03d-", nextFileNumber()) + name)
    do {
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try data.write(to: url)
    } catch {
      throw Failure("could not write \(url.path): \(error.localizedDescription)")
    }
    return url
  }

  /// A picture by name: a file, `baseline:<name>`, `last` or `now`, with the elements or capture that came with it.
  func load(_ reference: String) throws(Failure) -> Loaded {
    var url: URL
    if reference == "now" {
      // Every pixel, for measuring.
      let files = try runJob("shot elements max 8192", try parse("shot elements max 8192"), to: nil)
      url = files[0]
    } else if reference == "last" {
      guard let last = lastResult else { throw Failure("no shot or capture yet in this run (last)") }
      url = last
    } else if reference.hasPrefix("baseline:") {
      url = baselineDirectory.appendingPathComponent(String(reference.dropFirst(9)) + ".png")
    } else {
      url = URL(fileURLWithPath: (reference as NSString).expandingTildeInPath)
    }
    let name = reference == "now" || reference == "last" ? reference : url.deletingPathExtension().lastPathComponent
    // A capture: its capture.json, found beside a sheet or timeline too.
    let siblings = Self.siblings(of: url)
    let captureURL = url.pathExtension == "json" ? url : siblings("capture.json")
    if let captureURL, let data = try? Data(contentsOf: captureURL),
      let summary = try? JSONDecoder().decode(CaptureSummary.self, from: data)
    {
      var frames: [Bitmap] = []
      for cell in summary.cells {
        guard let frame = cell.frame, let file = siblings(frame), let data = try? Data(contentsOf: file),
          let bitmap = PNG.decode(data)
        else { break }
        frames.append(bitmap)
      }
      return Loaded(picture: nil, snapshot: nil, capture: summary, frames: frames.count == summary.cells.count ? frames : nil, name: name)
    }
    guard let data = try? Data(contentsOf: url) else { throw Failure("can't read \(url.path)") }
    guard let picture = PNG.decode(data) else { throw Failure("\(url.path) isn't a PNG") }
    var snapshot: Snapshot?
    if let json = siblings("elements.json"), let data = try? Data(contentsOf: json) {
      snapshot = try? JSONDecoder().decode(Snapshot.self, from: data)
    }
    return Loaded(picture: picture, snapshot: snapshot, capture: nil, frames: nil, name: name)
  }

  /// The files a job wrote beside `url`: `x.png` has `x-elements.json`, `004-shot.png` has `004-elements.json`.
  static func siblings(of url: URL) -> (String) -> URL? {
    let dir = url.deletingLastPathComponent()
    let stem = url.deletingPathExtension().lastPathComponent
    var prefixes = [stem + "-"]
    if stem.count >= 4, stem.prefix(3).allSatisfy(\.isNumber), stem.dropFirst(3).first == "-" {
      prefixes.append(String(stem.prefix(4)))
    }
    // A sheet or timeline's own stem: `x-timeline` belongs to `x`.
    for suffix in ["-sheet", "-timeline"] where stem.hasSuffix(suffix) { prefixes.append(String(stem.dropLast(suffix.count)) + "-") }
    if let dash = stem.range(of: "-sheet-", options: .backwards) { prefixes.append(String(stem[..<dash.lowerBound]) + "-") }
    return { part in
      for prefix in prefixes {
        let candidate = dir.appendingPathComponent(prefix + part)
        if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
      }
      return nil
    }
  }

  private func variants(_ kind: LocalCommand.Variants, shot: String, to path: String?) throws(Failure) {
    var shots: [(String, Loaded)] = []
    // Every variant at the content's own pixels, so the sheet scales them alike.
    let shot = shot.contains(" scale ") || shot.contains(" max ") ? shot : shot + " max 8192"
    func take(_ label: String) throws(Failure) {
      _ = try runJob("waitidle 300ms max 5s", try parse("waitidle 300ms max 5s"))
      let files = try runJob(shot, try parse(shot))
      shots.append((label, try load(files[0].path)))
    }
    switch kind {
    case .sizes(let sizes):
      for size in sizes {
        _ = try runJob("resize \(size)", try parse("resize \(size)"))
        try take(size)
      }
    case .appearance(let app):
      for (label, args) in [("light", "-AppleInterfaceStyle Light"), ("dark", "-AppleInterfaceStyle Dark")] {
        try relaunch(app, args)
        try take(label)
      }
    case .locale(let app, let languages):
      for lang in languages {
        try relaunch(app, "-AppleLanguages (\(lang)) -AppleLocale \(lang)")
        try take(lang)
      }
    }
    // One sheet, each variant boxed where it differs from the first (same size only).
    var cells: [Sheet.Cell] = []
    for (n, (label, loaded)) in shots.enumerated() {
      guard var picture = loaded.picture else { continue }
      var text = label
      if n > 0, let first = shots[0].1.picture, first.size == picture.size {
        let result = Compare.stills(
          Compare.Side(picture: first, snapshot: shots[0].1.snapshot, name: shots[0].0),
          Compare.Side(picture: picture, snapshot: loaded.snapshot, name: label))
        for r in result.regions { picture.stroke(r.rect.insetBy(-3), .changed, thickness: 3) }
        text += " (\(result.regions.count) differences)"
        emit("\(label) against \(shots[0].0):")
        for line in result.lines.dropFirst() { emit("  " + line) }
      }
      cells.append(Sheet.Cell(picture: picture, label: text))
    }
    let (pages, _) = Sheet.pages(cells, title: "variants: " + shots.map(\.0).joined(separator: ", "), preferred: 1, minimum: 0.1)
    emit("ok variants \(shots.count)")
    for (n, page) in pages.enumerated() {
      let url = try writeLocal(PNG.encode(page), name: n == 0 ? "variants.png" : "variants-\(n + 1).png", to: n == 0 ? path : nil)
      emit("file \(url.path)")
    }
  }

  /// Quits the app, starts it with `arguments`, waits for its window and shows it in this stream.
  private func relaunch(_ app: String, _ arguments: String) throws(Failure) {
    let quoted = app.contains(" ") ? "\"\(app)\"" : app
    _ = try? runJob("quit \(quoted)", try parse("quit \(quoted)"))
    Thread.sleep(forTimeInterval: 0.5)
    _ = try runJob("launch \(quoted) \(arguments)", try parse("launch \(quoted) \(arguments)"))
    _ = try runJob("waitwindow \(quoted) max 20s", try parse("waitwindow \(quoted) max 20s"))
    try run(.selectName((app as NSString).lastPathComponent.replacingOccurrences(of: ".app", with: "")))
  }
}
#endif
