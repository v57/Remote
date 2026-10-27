// remote-cli: a scriptable viewer for testing apps on a Remote host without a screen (an agent driving a Mac, or
// Windows apps in a VM). It connects, runs its commands one after another, prints one line per step and exits
// non-zero at the first thing that fails.
//
//   remote-cli <host:port> [options] [command ...]      each argument is one command
//   remote-cli <host:port> [options] --script <file>    one command per line, `#` comments, `-` reads stdin
//   remote-cli --browse [seconds]                       lists the hosts on the local network (Bonjour)
//
// `remote-cli --help` lists the commands.
#if os(macOS)
import CoreImage
import Foundation
import ImageIO
import Network
import RemoteCore
import RemoteKit
import RemoteTransport
import Security
import UniformTypeIdentifiers

let usage = """
  usage: remote-cli <host:port> [options] [command ...]
         remote-cli <host:port> [options] --script <file|->
         remote-cli --browse [seconds]   the hosts on the local network, as the app lists them (default 5 s)

  <host:port> can be bonjour:<name>, a host --browse found, connected to by its Bonjour service as the app does.

  options:
    --script <file>     commands from a file (one per line, # comments; - reads stdin), after any given as arguments
    --window <id>       ask the host for this window at connect (a host that lets viewers pick windows)
    --name <name>       the device name the host shows (default: "remote-cli on <this Mac>")
    --timeout <s>       how long to wait to connect, for the pairing approval and for each wait (default 30)
    --identity <name>   which of this Mac's remote-cli identities to use (default: default). A host approves an
                        identity once; each new build of remote-cli makes a new one (no keychain prompt)

  commands (x y: 0...1 of the stream's whole source, or pixels of the latest frame written like 640px):
    wait <seconds>                     sleep
    waitframe                          until a new decoded frame arrives
    screenshot <file.png>              the latest decoded frame as a PNG
    move x y                           pointer move
    click x y | rightclick x y | doubleclick x y
    drag x1 y1 x2 y2                   left button down, moves over ~200 ms, up
    scroll dy [dx]                     a trackpad scroll in points (positive dy moves the content down)
    key <name|0xHID> [modifier ...]    names: return tab escape space backspace delete up down left right home end
                                       pageup pagedown a-z 0-9 f1-f12; modifiers: cmd shift option control
    type <text>                        committed text (verbatim; wrap in "..." for edge spaces or \\n \\t \\" \\\\)
    windows                            the windows the host lets this viewer pick: id, size, app, title
    select <window id>                 show another window in this stream
    info                               the stream: codec, size, fps, bitrate, source size, window, title
    settings <dimension> <bitrate> <fps> <codec>   0/auto for automatic; codec h264, hevc, av1 or auto
    zoom x y w h | zoom full           stream only this part of the source, at full detail

  output: one line per step ("ok click 0.500 0.500"), errors on stderr.
  exit status: 0 done, 1 connection lost / timeout / failed step, 2 bad usage or command, 3 pairing denied.
  """

// MARK: - Output

func say(_ line: String) {
  FileHandle.standardOutput.write(Data((line + "\n").utf8))
}

func complain(_ line: String) {
  FileHandle.standardError.write(Data(("remote-cli: " + line + "\n").utf8))
}

func fmt(_ v: Double) -> String { String(format: "%.3f", v) }

/// A string in double quotes with `"`, `\` and control characters escaped, so names with spaces stay one field.
func quoted(_ s: String) -> String {
  var out = "\""
  for c in s.unicodeScalars {
    switch c {
    case "\"": out += "\\\""
    case "\\": out += "\\\\"
    case "\n": out += "\\n"
    case "\t": out += "\\t"
    case "\r": out += "\\r"
    default:
      if c.value < 0x20 { out += String(format: "\\u%04x", c.value) } else { out.unicodeScalars.append(c) }
    }
  }
  return out + "\""
}

struct Failure: Error {
  var message: String
  var code: Int32 = 1
  init(_ message: String, code: Int32 = 1) {
    self.message = message
    self.code = code
  }
}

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

enum KeyName {
  static let named: [String: UInt16] = {
    var keys: [String: UInt16] = [
      "return": 0x28, "enter": 0x28, "escape": 0x29, "esc": 0x29, "backspace": 0x2A, "tab": 0x2B, "space": 0x2C,
      "delete": 0x4C, "forwarddelete": 0x4C, "home": 0x4A, "pageup": 0x4B, "end": 0x4D, "pagedown": 0x4E,
      "right": 0x4F, "left": 0x50, "down": 0x51, "up": 0x52,
    ]
    for (i, c) in "abcdefghijklmnopqrstuvwxyz".enumerated() { keys[String(c)] = UInt16(0x04 + i) }
    for (i, c) in "1234567890".enumerated() { keys[String(c)] = UInt16(0x1E + i) }
    for i in 1...12 { keys["f\(i)"] = UInt16(0x3A + i - 1) }
    return keys
  }()

  /// Modifier names and the left-hand modifier key's HID usage.
  static let modifiers: [String: (KeyModifiers, UInt16)] = [
    "cmd": (.command, 0xE3), "command": (.command, 0xE3), "shift": (.shift, 0xE1), "option": (.option, 0xE2),
    "alt": (.option, 0xE2), "control": (.control, 0xE0), "ctrl": (.control, 0xE0),
  ]

  static func usage(_ token: String) throws(Failure) -> UInt16 {
    let t = token.lowercased()
    if t.hasPrefix("0x") {
      guard let v = UInt16(t.dropFirst(2), radix: 16), v > 0 else { throw Failure("bad HID usage \(token)") }
      return v
    }
    guard let v = named[t] else { throw Failure("unknown key \(token)") }
    return v
  }
}

enum Command: Sendable {
  case wait(Double)
  case waitFrame
  case screenshot(String)
  case move(Coordinate, Coordinate)
  case click(MouseButton, clicks: Int, Coordinate, Coordinate)
  case drag(Coordinate, Coordinate, Coordinate, Coordinate)
  case scroll(dy: Double, dx: Double)
  case key(usage: UInt16, name: String, modifiers: [(KeyModifiers, UInt16, String)])
  case type(String)
  case windows
  case select(UInt32)
  case info
  case settings(StreamSettings)
  case zoom(Coordinate, Coordinate, Coordinate, Coordinate)
  case zoomFull

  /// One command line; `type` keeps its text verbatim.
  init(parsing line: String) throws(Failure) {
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
      try count(2...2, "move x y")
      let c = try coords(2)
      self = .move(c[0], c[1])
    case "click", "rightclick", "doubleclick":
      try count(2...2, "\(verb) x y")
      let c = try coords(2)
      self = .click(verb == "rightclick" ? .right : .left, clicks: verb == "doubleclick" ? 2 : 1, c[0], c[1])
    case "drag":
      try count(4...4, "drag x1 y1 x2 y2")
      let c = try coords(4)
      self = .drag(c[0], c[1], c[2], c[3])
    case "scroll":
      try count(1...2, "scroll dy [dx]")
      self = .scroll(dy: try number(args[0], "dy"), dx: args.count > 1 ? try number(args[1], "dx") : 0)
    case "key":
      // `key a cmd shift`, also `key cmd+shift+a`.
      let parts = args.flatMap { $0.split(separator: "+").map(String.init) }
      guard !parts.isEmpty else { throw Failure("usage: key <name|0xHID> [cmd|shift|option|control ...]") }
      var key: (UInt16, String)?
      var modifiers: [(KeyModifiers, UInt16, String)] = []
      for part in parts {
        if let (flag, usage) = KeyName.modifiers[part.lowercased()] {
          if !modifiers.contains(where: { $0.0 == flag }) { modifiers.append((flag, usage, part.lowercased())) }
        } else {
          guard key == nil else { throw Failure("two keys in one key command: \(key!.1) and \(part)") }
          key = (try KeyName.usage(part), part.lowercased())
        }
      }
      guard let key else { throw Failure("key needs a key besides modifiers") }
      self = .key(usage: key.0, name: key.1, modifiers: modifiers)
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
      try count(1...1, "select <window id>")
      guard let id = UInt32(args[0]), id > 0 else { throw Failure("bad window id \(args[0])") }
      self = .select(id)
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

// MARK: - Session

/// The viewer and what it has seen so far. Callbacks arrive on arbitrary threads; commands wait on the condition.
final class Session: @unchecked Sendable {
  let viewer: RemoteViewer
  let timeout: Double
  private let condition = NSCondition()
  private var state: RemoteViewer.State = .connecting
  private var frame: VideoFrame?
  private var frameCount = 0
  /// `frameCount` when the host last announced the stream (a new size, codec or window).
  private var framesAtAnnouncement = 0
  private var windows: [WindowInfo]?
  private var shownPairing = false
  /// The session ended while the host was still deciding whether to let this device in.
  private var closedWhilePairing = false

  init(viewer: RemoteViewer, timeout: Double) {
    self.viewer = viewer
    self.timeout = timeout
    viewer.onStateChange = { [weak self] in self?.changed($0) }
    viewer.onFrame = { [weak self] frame in
      guard let self else { return }
      self.condition.withLock {
        self.frame = frame
        self.frameCount += 1
        self.condition.broadcast()
      }
    }
    viewer.onWindows = { [weak self] list in
      guard let self else { return }
      self.condition.withLock {
        self.windows = list
        self.condition.broadcast()
      }
    }
  }

  private func changed(_ new: RemoteViewer.State) {
    let showCode = condition.withLock { () -> String? in
      // The first reason stays: a host that declines also closes the link, which reports no reason.
      if case .closed = state { return nil }
      if case .closed = new, case .pairing = state { closedWhilePairing = true }
      state = new
      framesAtAnnouncement = frameCount
      condition.broadcast()
      if case .pairing(let code) = new, !shownPairing {
        shownPairing = true
        return code
      }
      return nil
    }
    if let showCode { say("pairing code \(Self.spaced(showCode)) — approve it on the host") }
  }

  /// Why the session ended, as a failure (exit status 3 when the host declined this device). Under the lock.
  private func closedFailure() -> Failure? {
    guard case .closed(let reason) = state else { return nil }
    // A host that declines may close the link before its answer arrives, so the reason can be missing.
    if reason == "The host declined this device." || (reason == nil && closedWhilePairing) {
      return Failure("the host declined this device (or closed the connection while pairing)", code: 3)
    }
    return Failure("connection closed\(reason.map { ": \($0)" } ?? " by the host")")
  }

  /// "123456" as "123 456", as the host shows it.
  static func spaced(_ code: String) -> String {
    guard code.count == 6, !code.contains(" ") else { return code }
    return "\(code.prefix(3)) \(code.suffix(3))"
  }

  /// Waits until `done` holds (checked under the lock), the session closes, or `seconds` pass.
  @discardableResult
  private func wait(_ seconds: Double, _ what: String, until done: () -> Bool) throws(Failure) -> Bool {
    let deadline = Date(timeIntervalSinceNow: seconds)
    condition.lock()
    defer { condition.unlock() }
    while !done() {
      if let failure = closedFailure() { throw failure }
      if !condition.wait(until: deadline) {
        if done() { return true }
        throw Failure("timed out after \(fmt(seconds)) s waiting for \(what)")
      }
    }
    return true
  }

  var streamInfo: StreamInfo? {
    condition.withLock {
      if case .streaming(let info) = state { return info }
      return nil
    }
  }

  // MARK: Connecting

  func connect() throws(Failure) {
    viewer.start()
    try wait(timeout, "the host to start the stream") {
      if case .streaming = state { return true }
      return false
    }
    // The stream is useful once a picture is here (pixel coordinates and screenshots need it).
    try wait(timeout, "the first frame") { frameCount > 0 }
  }

  func close() {
    viewer.close()
  }

  // MARK: Running commands

  private func latestFrame() throws(Failure) -> VideoFrame {
    try wait(timeout, "a frame") { frame != nil }
    return condition.withLock { frame! }
  }

  /// A coordinate as a fraction of the whole source along one axis.
  private func resolve(_ c: Coordinate, horizontal: Bool, isLength: Bool = false) throws(Failure) -> Double {
    switch c {
    case .fraction(let v): return v
    case .pixels(let px):
      let f = try latestFrame()
      let size = Double(horizontal ? f.width : f.height)
      guard px <= size else { throw Failure("\(Int(px))px is outside the \(f.width)x\(f.height) frame") }
      let origin = horizontal ? f.region.x : f.region.y
      let extent = horizontal ? f.region.width : f.region.height
      return (isLength ? 0 : origin) + px / size * extent
    }
  }

  private func point(_ x: Coordinate, _ y: Coordinate) throws(Failure) -> (Float, Float) {
    (Float(try resolve(x, horizontal: true)), Float(try resolve(y, horizontal: false)))
  }

  private func requireStreaming() throws(Failure) {
    let failure = condition.withLock { () -> Failure? in
      if let failure = closedFailure() { return failure }
      if case .streaming = state { return nil }
      return Failure("not streaming (\(state))")
    }
    if let failure { throw failure }
  }

  private func send(_ event: InputEvent) { viewer.send(event) }

  private static func pause(_ ms: Double) { Thread.sleep(forTimeInterval: ms / 1000) }

  func run(_ command: Command) throws(Failure) {
    try requireStreaming()
    switch command {
    case .wait(let s):
      // Wakes early only when the session ends.
      let deadline = Date(timeIntervalSinceNow: s)
      condition.lock()
      while closedFailure() == nil, condition.wait(until: deadline) {}
      let failure = closedFailure()
      condition.unlock()
      if let failure { throw failure }
      say("ok wait \(fmt(s))")

    case .waitFrame:
      let start = condition.withLock { frameCount }
      try wait(timeout, "a new frame") { frameCount > start }
      let f = condition.withLock { frame! }
      say("ok waitframe \(f.width)x\(f.height)")

    case .screenshot(let path):
      let f = try latestFrame()
      try Self.writePNG(f, to: path)
      say("ok screenshot \(path) \(f.width)x\(f.height)")

    case .move(let x, let y):
      let p = try point(x, y)
      send(.pointerMove(x: p.0, y: p.1))
      say("ok move \(fmt(Double(p.0))) \(fmt(Double(p.1)))")

    case .click(let button, let clicks, let x, let y):
      let p = try point(x, y)
      send(.pointerMove(x: p.0, y: p.1))
      Self.pause(20)
      for n in 1...clicks {
        send(.pointerButton(button, down: true, x: p.0, y: p.1, clicks: UInt8(n)))
        Self.pause(30)
        send(.pointerButton(button, down: false, x: p.0, y: p.1, clicks: UInt8(n)))
        if n < clicks { Self.pause(60) }
      }
      let verb = clicks == 2 ? "doubleclick" : button == .right ? "rightclick" : "click"
      say("ok \(verb) \(fmt(Double(p.0))) \(fmt(Double(p.1)))")

    case .drag(let x1, let y1, let x2, let y2):
      let a = try point(x1, y1)
      let b = try point(x2, y2)
      send(.pointerMove(x: a.0, y: a.1))
      Self.pause(20)
      send(.pointerButton(.left, down: true, x: a.0, y: a.1, clicks: 1))
      Self.pause(50)
      let steps = 10
      for i in 1...steps {
        let t = Float(i) / Float(steps)
        send(.pointerMove(x: a.0 + (b.0 - a.0) * t, y: a.1 + (b.1 - a.1) * t))
        Self.pause(20)
      }
      send(.pointerButton(.left, down: false, x: b.0, y: b.1, clicks: 1))
      say("ok drag \(fmt(Double(a.0))) \(fmt(Double(a.1))) \(fmt(Double(b.0))) \(fmt(Double(b.1)))")

    case .scroll(let dy, let dx):
      // A short trackpad gesture: fingers down, the distance in even steps, fingers up.
      let steps = 8
      send(.scroll(dx: 0, dy: 0, continuous: true, phase: .began))
      for _ in 0..<steps {
        Self.pause(16)
        send(.scroll(dx: Float(dx / Double(steps)), dy: Float(dy / Double(steps)), continuous: true, phase: .changed))
      }
      Self.pause(16)
      send(.scroll(dx: 0, dy: 0, continuous: true, phase: .ended))
      say("ok scroll \(fmt(dy)) \(fmt(dx))")

    case .key(let usage, let name, let modifiers):
      // As a keyboard sends it: modifier keys down, the key with their flags, then everything up.
      var flags: KeyModifiers = []
      for (flag, modifierUsage, _) in modifiers {
        flags.insert(flag)
        send(.key(usage: modifierUsage, down: true, modifiers: flags))
        Self.pause(10)
      }
      send(.key(usage: usage, down: true, modifiers: flags))
      Self.pause(30)
      send(.key(usage: usage, down: false, modifiers: flags))
      for (flag, modifierUsage, _) in modifiers.reversed() {
        Self.pause(10)
        flags.remove(flag)
        send(.key(usage: modifierUsage, down: false, modifiers: flags))
      }
      let mods = modifiers.map(\.2).joined(separator: " ")
      say("ok key \(name) 0x\(String(format: "%02X", usage))\(mods.isEmpty ? "" : " " + mods)")

    case .type(let text):
      send(.text(text))
      say("ok type \(quoted(text))")

    case .windows:
      condition.withLock { windows = nil }
      viewer.requestWindows()
      try wait(timeout, "the host's window list") { windows != nil }
      let list = condition.withLock { windows! }
      say("ok windows \(list.count)")
      for w in list {
        say("window \(w.id) \(w.width)x\(w.height) app=\(quoted(w.app)) title=\(quoted(w.title))")
      }

    case .select(let id):
      viewer.selectWindow(id)
      // The host may announce the window with a frame of the old one still in flight: wait for a picture of the
      // window's shape at the announced size.
      try wait(timeout, "the host to show window \(id)") {
        guard case .streaming(let info) = state, info.window == id, let frame else { return false }
        let shape = Double(info.width) / Double(max(info.height, 1))
        let sourceShape = Double(info.sourceWidth) / Double(max(info.sourceHeight, 1))
        return abs(shape / sourceShape - 1) < 0.03 && Self.showsStream(frame, info)
          && frameCount > framesAtAnnouncement
      }
      let info = streamInfo!
      say("ok select \(id) \(info.width)x\(info.height) title=\(quoted(info.title))")

    case .info:
      let info = streamInfo!
      let f = condition.withLock { frame }
      let frameText = f.map {
        " frame=\($0.width)x\($0.height) region=\(fmt($0.region.x)),\(fmt($0.region.y)),\(fmt($0.region.width)),\(fmt($0.region.height))"
      } ?? ""
      say(
        "ok info codec=\(info.codec) size=\(info.width)x\(info.height) fps=\(info.fps) bitrate=\(info.bitrate) source=\(info.sourceWidth)x\(info.sourceHeight) window=\(info.window) title=\(quoted(info.title))\(frameText)"
      )

    case .settings(let settings):
      viewer.setSettings(settings)
      let codec = settings.codec.map { "\($0)" } ?? "auto"
      // Wait until the host streams what was asked for (codec, frame rate and bitrate cap when given), so a
      // following `info` or screenshot sees it. A host may not offer it (a codec it lacks): warn and go on.
      let applied = (try? wait(min(timeout, 5), "the new settings") {
        guard case .streaming(let info) = state, let frame else { return false }
        return (settings.codec == nil || info.codec == settings.codec)
          && (settings.fps == 0 || info.fps == settings.fps)
          && (settings.maxBitrate == 0 || info.bitrate == settings.maxBitrate)
          && Self.showsStream(frame, info) && frameCount > framesAtAnnouncement
      }) != nil
      try requireStreaming()
      if !applied { complain("warning: the host hasn't applied these settings yet; check with info") }
      say("ok settings \(settings.maxDimension) \(settings.maxBitrate) \(settings.fps) \(codec)")

    case .zoom(let x, let y, let w, let h):
      let rect = NormalizedRect(
        x: try resolve(x, horizontal: true), y: try resolve(y, horizontal: false),
        width: try resolve(w, horizontal: true, isLength: true),
        height: try resolve(h, horizontal: false, isLength: true))
      guard !rect.isEmpty, rect.x + rect.width <= 1.0001, rect.y + rect.height <= 1.0001 else {
        throw Failure("zoom rectangle \(fmt(rect.x)) \(fmt(rect.y)) \(fmt(rect.width)) \(fmt(rect.height)) is outside the source")
      }
      try zoom(to: rect)

    case .zoomFull:
      try zoom(to: .full)
    }
  }

  /// Whether a decoded frame is a picture of the announced stream: its size, give or take a codec block.
  private static func showsStream(_ frame: VideoFrame, _ info: StreamInfo) -> Bool {
    abs(frame.width - Int(info.width)) < 16 && abs(frame.height - Int(info.height)) < 16
  }

  /// Sends the viewport and waits for a frame that shows it, so later pixel coordinates and screenshots match.
  private func zoom(to rect: NormalizedRect) throws(Failure) {
    viewer.setViewport(rect)
    func close(_ a: NormalizedRect, _ b: NormalizedRect) -> Bool {
      abs(a.x - b.x) < 0.01 && abs(a.y - b.y) < 0.01 && abs(a.width - b.width) < 0.01
        && abs(a.height - b.height) < 0.01
    }
    let shown = (try? wait(min(timeout, 5), "a frame of the new region") {
      frame.map { close($0.region, rect) } ?? false
    }) != nil
    let text = "\(fmt(rect.x)) \(fmt(rect.y)) \(fmt(rect.width)) \(fmt(rect.height))"
    if !shown {
      try requireStreaming()
      complain("warning: no frame of the new region yet (the host sends frames when the picture changes)")
    }
    say(rect.isFull ? "ok zoom full" : "ok zoom \(text)")
  }

  // MARK: Screenshots

  private static let context = CIContext(options: [.cacheIntermediates: false])

  static func writePNG(_ frame: VideoFrame, to path: String) throws(Failure) {
    let buffer = frame.image as! CVPixelBuffer
    let image = CIImage(cvPixelBuffer: buffer)
    let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let cgImage = context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: sRGB) else {
      throw Failure("could not convert the frame to an image")
    }
    let url = URL(fileURLWithPath: path)
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { throw Failure("could not write \(path)") }
    CGImageDestinationAddImage(destination, cgImage, nil)
    guard CGImageDestinationFinalize(destination) else { throw Failure("could not write \(path)") }
  }
}

// MARK: - Arguments

struct Options {
  var endpoint: NWEndpoint
  var display: String
  var window: UInt32 = 0
  var name = "remote-cli on \(Host.current().localizedName ?? "Mac")"
  var timeout = 30.0
  var identity = "default"
  var commands: [(text: String, command: Command)] = []
}

/// `host:port`, `[v6]:port` or a bare IPv6 address with a port after its last colon.
func parseEndpoint(_ s: String) throws(Failure) -> NWEndpoint {
  if s.hasPrefix("bonjour:") {
    let name = String(s.dropFirst("bonjour:".count))
    guard !name.isEmpty else { throw Failure("expected bonjour:<name>, got \(s)", code: 2) }
    return .service(name: name, type: QUICTransport.bonjourType, domain: "local", interface: nil)
  }
  var host: Substring
  var port: Substring
  if s.hasPrefix("["), let close = s.firstIndex(of: "]") {
    host = s[s.index(after: s.startIndex)..<close]
    let rest = s[s.index(after: close)...]
    guard rest.hasPrefix(":") else { throw Failure("expected host:port, got \(s)", code: 2) }
    port = rest.dropFirst()
  } else {
    guard let colon = s.lastIndex(of: ":") else { throw Failure("expected host:port, got \(s)", code: 2) }
    host = s[..<colon]
    port = s[s.index(after: colon)...]
  }
  guard !host.isEmpty, let number = UInt16(port), number > 0, let nwPort = NWEndpoint.Port(rawValue: number) else {
    throw Failure("expected host:port, got \(s)", code: 2)
  }
  return .hostPort(host: NWEndpoint.Host(String(host)), port: nwPort)
}

func parseOptions(_ arguments: [String]) throws(Failure) -> Options {
  var rest = arguments[...]
  var target: String?
  var lines: [String] = []
  var scripts: [String] = []
  var window: UInt32 = 0
  var name: String?
  var timeout = 30.0
  var identity = "default"
  func value(_ flag: String) throws(Failure) -> String {
    guard let v = rest.popFirst() else { throw Failure("\(flag) needs a value", code: 2) }
    return v
  }
  while let arg = rest.popFirst() {
    switch arg {
    case "-h", "--help", "help":
      say(usage)
      exit(0)
    case "--script": scripts.append(try value(arg))
    case "--window":
      let v = try value(arg)
      guard let id = UInt32(v), id > 0 else { throw Failure("bad window id \(v)", code: 2) }
      window = id
    case "--name": name = try value(arg)
    case "--identity":
      let v = try value(arg)
      guard !v.isEmpty, v.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else {
        throw Failure("bad identity name \(v) (letters, digits, - and _)", code: 2)
      }
      identity = v
    case "--timeout":
      let v = try value(arg)
      guard let t = Double(v), t > 0, t.isFinite else { throw Failure("bad timeout \(v)", code: 2) }
      timeout = t
    case "--":
      lines.append(contentsOf: rest)
      rest = []
    default:
      if arg.hasPrefix("--") { throw Failure("unknown option \(arg)", code: 2) }
      if target == nil { target = arg } else { lines.append(arg) }
    }
  }
  guard let target else { throw Failure("missing <host:port>\n\(usage)", code: 2) }
  var options = Options(endpoint: try parseEndpoint(target), display: target)
  options.window = window
  options.timeout = timeout
  options.identity = identity
  if let name { options.name = name }

  var numbered: [(String, String)] = lines.enumerated().map { ("argument \($0.offset + 1)", $0.element) }
  for script in scripts {
    let text: String
    if script == "-" {
      text = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
    } else {
      guard let t = try? String(contentsOfFile: (script as NSString).expandingTildeInPath, encoding: .utf8) else {
        throw Failure("can't read script \(script)", code: 2)
      }
      text = t
    }
    for (i, line) in text.components(separatedBy: .newlines).enumerated() {
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
      numbered.append(("\(script):\(i + 1)", trimmed))
    }
  }
  // Every command is checked before connecting, so a typo fails at once instead of halfway through a run.
  for (place, line) in numbered {
    do throws(Failure) {
      options.commands.append((line.trimmingCharacters(in: .whitespaces), try Command(parsing: line)))
    } catch {
      throw Failure("\(place): \(error.message): \(line)", code: 2)
    }
  }
  return options
}

// MARK: - Main

/// This executable's code directory hash, which the keychain ties the identity's key to.
func buildID() -> String {
  var code: SecCode?
  var staticCode: SecStaticCode?
  var info: CFDictionary?
  guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
    SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
    SecCodeCopySigningInformation(staticCode, [], &info) == errSecSuccess,
    let hash = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data
  else {
    // Unsigned: the file's modification date stands in.
    let path = Bundle.main.executablePath ?? CommandLine.arguments[0]
    let date = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    return "mtime:\(date?.timeIntervalSince1970 ?? 0)"
  }
  return "cdhash:" + hash.map { String(format: "%02x", $0) }.joined()
}

setvbuf(stdout, nil, _IOLBF, 0)
if CommandLine.arguments.dropFirst().first == "--browse" {
  // The app's HostBrowser: print each host as it appears, then the list once the time is up.
  let seconds = CommandLine.arguments.dropFirst(2).first.flatMap(Double.init) ?? 5
  let browser = HostBrowser()
  final class Seen: @unchecked Sendable {
    let lock = NSLock()
    var names: [String] = []
  }
  let seen = Seen()
  browser.start { hosts in
    for host in hosts {
      let isNew = seen.lock.withLock { () -> Bool in
        guard !seen.names.contains(host.name) else { return false }
        seen.names.append(host.name)
        return true
      }
      if isNew { say("found \(host.name) (\(host.endpoint))") }
    }
  }
  Thread.sleep(forTimeInterval: seconds)
  browser.stop()
  let names = seen.lock.withLock { seen.names }
  say(names.isEmpty ? "no hosts" : "hosts: " + names.joined(separator: ", "))
  exit(0)
}
let options: Options
do throws(Failure) {
  options = try parseOptions(Array(CommandLine.arguments.dropFirst()))
} catch {
  complain(error.message)
  exit(error.code)
}

// The keychain identity belongs to the build that made it: the login keychain asks for its password before another
// build (a new ad-hoc signature) may sign with its key, which would block a headless run until it times out. So a new
// build replaces the identity, which needs no prompt, and the host asks to approve this device again.
let identityLabel = options.identity == "default" ? "dev.v57.remote.cli" : "dev.v57.remote.cli.\(options.identity)"
let identity: DeviceIdentity
do {
  let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("dev.v57.remote.cli")
  let marker = directory.appendingPathComponent("\(options.identity).build")
  let build = buildID()
  let madeBy = try? String(contentsOf: marker, encoding: .utf8)
  if madeBy != build {
    DeviceIdentity.delete(label: identityLabel)
    if madeBy != nil { say("new build: a new identity for this device (approve it on the host)") }
  }
  identity = try DeviceIdentity.loadOrCreate(label: identityLabel, name: options.name)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  try build.write(to: marker, atomically: true, encoding: .utf8)
} catch {
  complain("no device identity in the keychain: \(error)")
  exit(1)
}

let viewer = RemoteViewer(
  deviceName: options.name, connection: QUICTransport.connect(to: options.endpoint, identity: identity),
  trust: MemoryTrustStore(), window: options.window)
// A link that fails mid-run (a VM's network hiccup) is reached again the same way; the stream carries on.
let endpoint = options.endpoint
viewer.reconnect = { QUICTransport.connect(to: endpoint, identity: identity) }
let session = Session(viewer: viewer, timeout: options.timeout)

let finishing = NSLock()
nonisolated(unsafe) var finished = false

/// Prints `error`, says goodbye to the host (it serves one viewer at a time) and exits once the goodbye had time to
/// leave. Only the first call does: an interrupt can arrive while a command fails.
@Sendable func finish(_ code: Int32, _ error: String? = nil) -> Never {
  if !finishing.withLock({ () -> Bool in defer { finished = true }; return !finished }) {
    while true { Thread.sleep(forTimeInterval: 60) }
  }
  if let error { complain(error) }
  session.close()
  Thread.sleep(forTimeInterval: 0.2)
  exit(code)
}

signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
var signalSources: [DispatchSourceSignal] = []
for sig in [SIGINT, SIGTERM] {
  let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
  source.setEventHandler { @Sendable in finish(130, "interrupted") }
  source.resume()
  signalSources.append(source)
}

let commands = options.commands
let display = options.display
Thread.detachNewThread {
  do throws(Failure) {
    say("connecting to \(display)")
    try session.connect()
    if let info = session.streamInfo {
      say(
        "ok connected \(info.codec) \(info.width)x\(info.height) source=\(info.sourceWidth)x\(info.sourceHeight) window=\(info.window) title=\(quoted(info.title))"
      )
    }
  } catch {
    finish(error.code, "connect failed: \(error.message)")
  }
  for (text, command) in commands {
    do throws(Failure) {
      try session.run(command)
    } catch {
      finish(error.code, "\(text): \(error.message)")
    }
  }
  finish(0)
}

dispatchMain()
#else
print("remote-cli runs on macOS")
#endif
