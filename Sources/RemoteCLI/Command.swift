#if os(macOS)
import Foundation
import RemoteCore
import RemoteInspect

// MARK: - Commands

/// A coordinate as written: a fraction of the whole source, or pixels of the latest frame.
enum Coordinate: Sendable, Equatable {
  case fraction(Double)
  case pixels(Double)

  init(parsing token: String) throws(Failure) {
    if token.hasSuffix("px") {
      guard let v = Double(token.dropLast(2)), v.isFinite, v >= 0 else { throw Failure("bad pixel value \(token)") }
      self = .pixels(v)
    } else {
      guard let v = Double(token), v.isFinite else { throw Failure("bad coordinate \(token)") }
      guard (0...1).contains(v) else {
        throw Failure("coordinate \(token) is outside 0...1 (write pixels as \(token)px)")
      }
      self = .fraction(v)
    }
  }
}

enum Command: Sendable {
  case wait(Double)
  case waitFrame
  case screenshot(String)
  /// Pointer commands hold their modifier keys (`click 0.5 0.5 option`) down around them.
  case move(Coordinate, Coordinate, modifiers: [KeyChord.Modifier] = [])
  case click(MouseButton, clicks: Int, Coordinate, Coordinate, modifiers: [KeyChord.Modifier] = [])
  case drag(Coordinate, Coordinate, Coordinate, Coordinate, modifiers: [KeyChord.Modifier] = [])
  case scroll(dy: Double, dx: Double)
  case key(KeyChord)
  case type(String)
  case windows
  case select(UInt32)
  /// A window by its app or the start of its title.
  case selectName(String)
  case info
  case settings(StreamSettings)
  case zoom(Coordinate, Coordinate, Coordinate, Coordinate)
  case zoomFull
  case input(InputMode)
  /// Run on the host (RemoteInspect's `Job`): stills, captures, elements, waits, input at anchored or element
  /// points, and the host tools. The line travels as written.
  case job(String, Job, to: String?)
  /// Run here, over pictures from the host (`compare`, `measure`, `baseline`, `variants`).
  case local(LocalCommand, to: String?)

  /// Jobs only the host can run, never local commands.
  static let jobVerbs: Set<String> = [
    "shot", "capture", "elements", "mark", "waitidle", "waitfor", "waitwindow", "launch", "quit", "logs", "clipboard",
    "resize",
  ]

  /// A local command when it is one (fractions and pixels of the stream, as before), otherwise a host job:
  /// `click right-20 bottom-20`, `click "Save"` and `shot` are jobs.
  init(parsing line: String) throws(Failure) {
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    let verb = trimmed.prefix { $0 != " " && $0 != "\t" }.lowercased()
    if LocalCommand.verbs.contains(verb) {
      let arrow = Self.redirect(trimmed)
      self = .local(try LocalCommand(parsing: arrow?.line ?? trimmed), to: arrow?.path)
      return
    }
    if !Self.jobVerbs.contains(verb) {
      do throws(Failure) {
        self = try Command(local: trimmed)
        return
      } catch {
        guard ["click", "rightclick", "doubleclick", "move", "drag", "scroll"].contains(verb),
          let job = try? Job.parse(trimmed)
        else { throw error }
        self = .job(trimmed, job, to: nil)
        return
      }
    }
    // `shot … > file.png` names the file the first part goes to.
    var text = trimmed
    var path: String?
    if let arrow = Self.redirect(trimmed) {
      text = arrow.line
      path = arrow.path
    }
    do throws(InspectError) {
      self = .job(text, try Job.parse(text), to: path)
    } catch {
      throw Failure(error.message)
    }
  }

  /// `line > path`, outside quotes.
  static func redirect(_ line: String) -> (line: String, path: String)? {
    var inQuotes = false
    var escaping = false
    var arrow: String.Index?
    for i in line.indices {
      let c = line[i]
      if escaping { escaping = false } else if c == "\\" { escaping = inQuotes } else if c == "\"" { inQuotes.toggle() }
      else if c == ">", !inQuotes { arrow = i }
    }
    guard let arrow else { return nil }
    var path = line[line.index(after: arrow)...].trimmingCharacters(in: .whitespaces)
    if path.count >= 2, path.hasPrefix("\""), path.hasSuffix("\"") { path = String(path.dropFirst().dropLast()) }
    guard !path.isEmpty else { return nil }
    return (line[..<arrow].trimmingCharacters(in: .whitespaces), path)
  }

  /// One local command line; `type` keeps its text verbatim.
  init(local line: String) throws(Failure) {
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    let words = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
    guard let verb = words.first?.lowercased() else { throw Failure("empty command") }
    let args = Array(words.dropFirst())
    func count(_ n: ClosedRange<Int>, _ form: String) throws(Failure) {
      guard n.contains(args.count) else { throw Failure("usage: \(form)") }
    }
    func number(_ s: String, _ what: String) throws(Failure) -> Double {
      guard let v = Double(s), v.isFinite else { throw Failure("bad \(what) \(s)") }
      return v
    }
    func held(after n: Int) throws(Failure) -> [KeyChord.Modifier] {
      do throws(InspectError) {
        return try KeyName.held(Array(args.dropFirst(n)), after: verb)
      } catch {
        throw Failure(error.message)
      }
    }
    func coords(_ n: Int) throws(Failure) -> [Coordinate] {
      var result: [Coordinate] = []
      for a in args.prefix(n) { result.append(try Coordinate(parsing: a)) }
      return result
    }
    switch verb {
    case "wait":
      try count(1...1, "wait <seconds>")
      let s = try number(args[0], "seconds")
      guard s >= 0 else { throw Failure("bad seconds \(args[0])") }
      self = .wait(s)
    case "waitframe":
      try count(0...0, "waitframe")
      self = .waitFrame
    case "screenshot":
      guard trimmed.count > verb.count else { throw Failure("usage: screenshot <file.png>") }
      var path = String(trimmed.dropFirst(verb.count)).trimmingCharacters(in: .whitespaces)
      if path.count >= 2, path.hasPrefix("\""), path.hasSuffix("\"") { path = try Self.unescape(path) }
      self = .screenshot((path as NSString).expandingTildeInPath)
    case "move":
      try count(2...10, "move x y [cmd|shift|option|control ...]")
      let c = try coords(2)
      self = .move(c[0], c[1], modifiers: try held(after: 2))
    case "click", "rightclick", "doubleclick":
      try count(2...10, "\(verb) x y [cmd|shift|option|control ...]")
      let c = try coords(2)
      self = .click(
        verb == "rightclick" ? .right : .left, clicks: verb == "doubleclick" ? 2 : 1, c[0], c[1],
        modifiers: try held(after: 2))
    case "drag":
      try count(4...12, "drag x1 y1 x2 y2 [cmd|shift|option|control ...]")
      let c = try coords(4)
      self = .drag(c[0], c[1], c[2], c[3], modifiers: try held(after: 4))
    case "scroll":
      try count(1...2, "scroll dy [dx]")
      self = .scroll(dy: try number(args[0], "dy"), dx: args.count > 1 ? try number(args[1], "dx") : 0)
    case "key":
      // `key a cmd shift`, also `key cmd+shift+a`.
      do throws(InspectError) {
        self = .key(try KeyName.chord(args))
      } catch {
        throw Failure(error.message)
      }
    case "type":
      guard trimmed.count > verb.count + 1 else { throw Failure("usage: type <text>") }
      var text = String(trimmed.dropFirst(verb.count + 1))
      // Leading spaces after `type ` are part of the text only when quoted.
      text = String(text.drop(while: { $0 == " " || $0 == "\t" }))
      if text.count >= 2, text.hasPrefix("\""), text.hasSuffix("\"") { text = try Self.unescape(text) }
      self = .type(text)
    case "windows":
      try count(0...0, "windows")
      self = .windows
    case "select":
      guard !args.isEmpty else { throw Failure("usage: select <window id | app or title>") }
      if args.count == 1, let id = UInt32(args[0]), id > 0 {
        self = .select(id)
      } else {
        var name = String(trimmed.dropFirst(verb.count)).trimmingCharacters(in: .whitespaces)
        if name.count >= 2, name.hasPrefix("\""), name.hasSuffix("\"") { name = try Self.unescape(name) }
        self = .selectName(name)
      }
    case "info":
      try count(0...0, "info")
      self = .info
    case "settings":
      try count(4...4, "settings <dimension> <bitrate> <fps> <codec|auto>")
      func auto(_ s: String, _ what: String, max: Double) throws(Failure) -> Double {
        if s.lowercased() == "auto" { return 0 }
        let v = try number(s, what)
        guard v >= 0, v <= max, v == v.rounded() else { throw Failure("bad \(what) \(s)") }
        return v
      }
      let codec: VideoCodec? =
        switch args[3].lowercased() {
        case "auto", "0": nil
        case "h264": .h264
        case "hevc", "h265": .hevc
        case "av1": .av1
        default: throw Failure("unknown codec \(args[3]) (h264, hevc, av1, auto)")
        }
      self = .settings(
        StreamSettings(
          maxDimension: UInt16(try auto(args[0], "dimension", max: 65535)),
          maxBitrate: UInt32(try auto(args[1], "bitrate", max: 4_294_967_295)),
          fps: UInt8(try auto(args[2], "fps", max: 255)), codec: codec))
    case "input":
      try count(1...1, "input background | mouse")
      switch args[0].lowercased() {
      case "background": self = .input(.background)
      case "mouse": self = .input(.localMouse)
      default: throw Failure("unknown input mode \(args[0]) (background, mouse)")
      }
    case "zoom":
      if args.count == 1, args[0].lowercased() == "full" {
        self = .zoomFull
      } else {
        try count(4...4, "zoom x y w h | zoom full")
        let c = try coords(4)
        self = .zoom(c[0], c[1], c[2], c[3])
      }
    default:
      throw Failure("unknown command \(verb)")
    }
  }

  static func unescape(_ quoted: String) throws(Failure) -> String {
    var out = ""
    var escaping = false
    for c in quoted.dropFirst().dropLast() {
      if escaping {
        switch c {
        case "n": out.append("\n")
        case "t": out.append("\t")
        case "r": out.append("\r")
        case "\"": out.append("\"")
        case "\\": out.append("\\")
        default: throw Failure("unknown escape \\\(c) in \(quoted)")
        }
        escaping = false
      } else if c == "\\" {
        escaping = true
      } else {
        out.append(c)
      }
    }
    if escaping { throw Failure("dangling \\ in \(quoted)") }
    return out
  }
}
#endif
