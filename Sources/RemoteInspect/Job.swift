import Foundation
import RemoteCore

/// Key names and HID usages, shared by remote-cli's local commands and the host's jobs.
public enum KeyName {
  public static let named: [String: UInt16] = {
    var keys: [String: UInt16] = [
      "return": 0x28, "enter": 0x28, "escape": 0x29, "esc": 0x29, "backspace": 0x2A, "tab": 0x2B, "space": 0x2C,
      "delete": 0x4C, "forwarddelete": 0x4C, "home": 0x4A, "pageup": 0x4B, "end": 0x4D, "pagedown": 0x4E,
      "right": 0x4F, "left": 0x50, "down": 0x51, "up": 0x52,
    ]
    for (i, c) in "abcdefghijklmnopqrstuvwxyz".enumerated() { keys[String(c)] = UInt16(0x04 + i) }
    for (i, c) in "1234567890".enumerated() { keys[String(c)] = UInt16(0x1E + i) }
    for i in 1...12 { keys["f\(i)"] = UInt16(0x3A + i - 1) }
    // Punctuation, by character or name (`key , cmd` or `key comma cmd` opens a Mac app's Settings).
    let punctuation: [(String, String, UInt16)] = [
      ("-", "minus", 0x2D), ("=", "equal", 0x2E), ("[", "leftbracket", 0x2F), ("]", "rightbracket", 0x30),
      ("\\", "backslash", 0x31), (";", "semicolon", 0x33), ("'", "quote", 0x34), ("`", "grave", 0x35),
      (",", "comma", 0x36), (".", "period", 0x37), ("/", "slash", 0x38),
    ]
    for (character, name, usage) in punctuation {
      keys[character] = usage
      keys[name] = usage
    }
    return keys
  }()

  /// Modifier names and the left-hand modifier key's HID usage.
  public static let modifiers: [String: (KeyModifiers, UInt16)] = [
    "cmd": (.command, 0xE3), "command": (.command, 0xE3), "shift": (.shift, 0xE1), "option": (.option, 0xE2),
    "alt": (.option, 0xE2), "control": (.control, 0xE0), "ctrl": (.control, 0xE0),
  ]

  public static func usage(_ token: String) throws(InspectError) -> UInt16 {
    let t = token.lowercased()
    if t.hasPrefix("0x") {
      guard let v = UInt16(t.dropFirst(2), radix: 16), v > 0 else { throw InspectError("bad HID usage \(token)") }
      return v
    }
    guard let v = named[t] else { throw InspectError("unknown key \(token)") }
    return v
  }

  /// `a cmd shift` or `cmd+shift+a`: the key and its modifiers in the order given.
  public static func chord(_ words: [String]) throws(InspectError) -> KeyChord {
    let parts = words.flatMap { $0.split(separator: "+").map(String.init) }
    guard !parts.isEmpty else { throw InspectError("usage: key <name|0xHID> [cmd|shift|option|control ...]") }
    var key: (UInt16, String)?
    var modifiers: [KeyChord.Modifier] = []
    for part in parts {
      if let (flag, usage) = KeyName.modifiers[part.lowercased()] {
        if !modifiers.contains(where: { $0.flag == flag }) {
          modifiers.append(KeyChord.Modifier(flag: flag, usage: usage, name: part.lowercased()))
        }
      } else {
        guard key == nil else { throw InspectError("two keys in one key command: \(key!.1) and \(part)") }
        key = (try usage(part), part.lowercased())
      }
    }
    guard let key else { throw InspectError("key needs a key besides modifiers") }
    return KeyChord(usage: key.0, name: key.1, modifiers: modifiers)
  }

  /// The modifier keys held through a pointer command (`click x y option`, `click "Save" cmd+shift`): only modifier
  /// names, each once, in the order given.
  public static func held(_ words: [String], after verb: String) throws(InspectError) -> [KeyChord.Modifier] {
    var modifiers: [KeyChord.Modifier] = []
    for part in words.flatMap({ $0.split(separator: "+").map(String.init) }) {
      guard let (flag, usage) = KeyName.modifiers[part.lowercased()] else {
        throw InspectError("unexpected \(part) after \(verb) (modifiers: cmd, shift, option, control)")
      }
      if !modifiers.contains(where: { $0.flag == flag }) {
        modifiers.append(KeyChord.Modifier(flag: flag, usage: usage, name: part.lowercased()))
      }
    }
    return modifiers
  }
}

public struct KeyChord: Sendable, Equatable {
  public struct Modifier: Sendable, Equatable {
    public var flag: KeyModifiers
    public var usage: UInt16
    public var name: String
  }
  public var usage: UInt16
  public var name: String
  public var modifiers: [Modifier]

  public var description: String {
    let mods = modifiers.map(\.name).joined(separator: " ")
    return "\(name) 0x\(String(format: "%02X", usage))\(mods.isEmpty ? "" : " " + mods)"
  }
}

/// Input the host posts itself: as a job's trigger (`capture … then click "Save"`), or for points only the host can
/// work out (anchored, element).
///
/// Pointer commands take modifier keys after their points (`click "Folder" option`): the host holds them down around
/// the command, as someone at the Mac would.
public enum InputAction: Sendable, Equatable {
  case click(MouseButton, clicks: Int, PointSpec, modifiers: [KeyChord.Modifier] = [])
  case move(PointSpec, modifiers: [KeyChord.Modifier] = [])
  case drag(PointSpec, PointSpec, modifiers: [KeyChord.Modifier] = [])
  case scroll(dy: Double, dx: Double, at: PointSpec?)
  case key(KeyChord)
  case type(String)

  public static func parse(_ tokens: [Token]) throws(InspectError) -> InputAction {
    guard let verb = tokens.first?.text.lowercased(), tokens.first?.quoted == false else {
      throw InspectError("expected an input command (click, doubleclick, rightclick, move, drag, scroll, key, type)")
    }
    var i = 1
    func end() throws(InspectError) {
      if i < tokens.count { throw InspectError("unexpected \(tokens[i].written) after \(verb)") }
    }
    /// The modifier keys that end a pointer command.
    func held() throws(InspectError) -> [KeyChord.Modifier] {
      if let quoted = tokens[i...].first(where: \.quoted) {
        throw InspectError("unexpected \(quoted.written) after \(verb)")
      }
      return try KeyName.held(tokens[i...].map(\.text), after: verb)
    }
    switch verb {
    case "click", "rightclick", "doubleclick":
      let point = try PointSpec.parse(tokens, &i)
      return .click(
        verb == "rightclick" ? .right : .left, clicks: verb == "doubleclick" ? 2 : 1, point, modifiers: try held())
    case "move":
      let point = try PointSpec.parse(tokens, &i)
      return .move(point, modifiers: try held())
    case "drag":
      let a = try PointSpec.parse(tokens, &i)
      if i < tokens.count, tokens[i].text.lowercased() == "to", !tokens[i].quoted { i += 1 }
      let b = try PointSpec.parse(tokens, &i)
      return .drag(a, b, modifiers: try held())
    case "scroll":
      guard i < tokens.count, let dy = Double(tokens[i].text) else { throw InspectError("usage: scroll dy [dx] [at <point>]") }
      i += 1
      var dx = 0.0
      if i < tokens.count, let v = Double(tokens[i].text) {
        dx = v
        i += 1
      }
      var at: PointSpec?
      if i < tokens.count, tokens[i].text.lowercased() == "at" {
        i += 1
        at = try PointSpec.parse(tokens, &i)
      }
      try end()
      return .scroll(dy: dy, dx: dx, at: at)
    case "key":
      return .key(try KeyName.chord(tokens.dropFirst().map(\.text)))
    case "type":
      guard tokens.count > 1 else { throw InspectError("usage: type <text>") }
      return .type(tokens.dropFirst().map(\.text).joined(separator: " "))
    default:
      throw InspectError("unknown input command \(verb)")
    }
  }

  /// The words of the command again.
  public var verb: String {
    switch self {
    case .click(let button, let clicks, _, _): clicks == 2 ? "doubleclick" : button == .right ? "rightclick" : "click"
    case .move: "move"
    case .drag: "drag"
    case .scroll: "scroll"
    case .key: "key"
    case .type: "type"
    }
  }

  /// The modifier keys a pointer command holds; none for the others.
  public var heldModifiers: [KeyChord.Modifier] {
    switch self {
    case .click(_, _, _, let m), .move(_, let m), .drag(_, _, let m): m
    case .scroll, .key, .type: []
    }
  }
}

/// A command the host runs for a viewer (Ideas/Remote Agents.md). Its text is what travels; the host parses it with
/// this, remote-cli checks it with this before connecting.
public enum Job: Sendable, Equatable {
  public struct Shot: Sendable, Equatable {
    /// How a shot is scaled without `scale` or `max`: a quarter of the content's pixels (half its points on a 2×
    /// screen), enough to see the layout for about a sixteenth of the tokens; ask for more where detail matters.
    public static let defaultScale = 0.25
    public var area: AreaSpec = .full
    public var at: TimeSpec?
    public var scale: Double?
    public var maxSide: Int?
    public var grid = false
    public var elements = false
  }

  public struct Capture: Sendable, Equatable {
    public var fps = 30
    public var duration: Duration?
    public var untilIdle = false
    public var maxDuration = Duration(ms: 3000)
    public var area: AreaSpec = .full
    public var follow = false
    public var scale: Double?
    public var maxSide: Int?
    public var changesOnly = false
    public var audio = false
    public var wav = false
    public var frames = false
    public var trigger: InputAction?
  }

  case shot(Shot)
  case capture(Capture)
  case elements
  case mark(String)
  case waitIdle(quiet: Duration, max: Duration)
  case waitFor(String, gone: Bool, max: Duration)
  case input(InputAction)
  case launch(String, arguments: [String])
  case quit(String)
  case logs(String?)
  case clipboard(set: String?)
  case resize(Length, Length)
  case waitWindow(String, max: Duration)

  public static func parse(_ line: String) throws(InspectError) -> Job {
    let tokens = try Token.split(line)
    guard let first = tokens.first, !first.quoted else { throw InspectError("empty job") }
    let verb = first.text.lowercased()
    var i = 1
    func next(_ what: String) throws(InspectError) -> Token {
      guard i < tokens.count else { throw InspectError("\(tokens[i - 1].text) needs \(what)") }
      defer { i += 1 }
      return tokens[i]
    }
    switch verb {
    case "shot":
      var shot = Shot()
      while i < tokens.count {
        let word = tokens[i].text.lowercased()
        i += 1
        switch word {
        case "region": shot.area = try AreaSpec.parse(tokens, &i)
        case "at": shot.at = try TimeSpec(parsing: try next("a time").text)
        case "scale": shot.scale = try positive(try next("a factor").text, "scale")
        case "max": shot.maxSide = Int(try positive(try next("pixels").text, "max"))
        case "grid": shot.grid = true
        case "elements": shot.elements = true
        default: throw InspectError("unknown shot option \(word)")
        }
      }
      if shot.area == .auto { throw InspectError("region auto is for captures") }
      return .shot(shot)

    case "capture":
      var capture = Capture()
      while i < tokens.count {
        let word = tokens[i].text.lowercased()
        i += 1
        switch word {
        case "fps":
          let v = try positive(try next("a frame rate").text, "fps")
          capture.fps = min(Int(v), 240)
        case "for": capture.duration = try Duration(parsing: try next("a duration").text)
        case "until":
          guard try next("idle").text.lowercased() == "idle" else { throw InspectError("until takes idle") }
          capture.untilIdle = true
        case "max":
          let v = try next("a duration or pixels").text
          if Duration.isDuration(v) { capture.maxDuration = try Duration(parsing: v) } else {
            capture.maxSide = Int(try positive(v.lowercased().replacingOccurrences(of: "px", with: ""), "max"))
          }
        case "region": capture.area = try AreaSpec.parse(tokens, &i)
        case "follow": capture.follow = true
        case "scale": capture.scale = try positive(try next("a factor").text, "scale")
        case "changes": capture.changesOnly = true
        case "audio": capture.audio = true
        case "wav":
          capture.audio = true
          capture.wav = true
        case "frames": capture.frames = true
        case "then":
          capture.trigger = try InputAction.parse(Array(tokens[i...]))
          i = tokens.count
        default: throw InspectError("unknown capture option \(word)")
        }
      }
      if capture.duration == nil && !capture.untilIdle { throw InspectError("capture needs for <duration> or until idle") }
      if let d = capture.duration, d.microseconds > 30_000_000 { throw InspectError("captures last at most 30 s") }
      return .capture(capture)

    case "elements":
      return .elements
    case "mark":
      let name = try next("a name").text
      return .mark(name)
    case "waitidle":
      var quiet = Duration(ms: 300)
      var max = Duration(ms: 10_000)
      while i < tokens.count {
        let word = tokens[i].text.lowercased()
        if word == "max" {
          i += 1
          max = try Duration(parsing: try next("a duration").text)
        } else {
          quiet = try Duration(parsing: try next("a duration").text)
        }
      }
      return .waitIdle(quiet: quiet, max: max)
    case "waitfor":
      var gone = false
      if i < tokens.count, !tokens[i].quoted, tokens[i].text.lowercased() == "gone" {
        gone = true
        i += 1
      }
      let reference = try next("an element").text
      var max = Duration(ms: 10_000)
      if i + 1 < tokens.count, tokens[i].text.lowercased() == "max" { max = try Duration(parsing: tokens[i + 1].text) }
      return .waitFor(reference, gone: gone, max: max)
    case "waitwindow":
      let name = try next("an app or title").text
      var max = Duration(ms: 15_000)
      if i + 1 < tokens.count, tokens[i].text.lowercased() == "max" { max = try Duration(parsing: tokens[i + 1].text) }
      return .waitWindow(name, max: max)
    case "click", "rightclick", "doubleclick", "move", "drag", "scroll", "key", "type":
      return .input(try InputAction.parse(tokens))
    case "launch":
      let app = try next("an app or path").text
      return .launch(app, arguments: tokens[i...].map(\.text))
    case "quit":
      return .quit(try next("an app").text)
    case "logs":
      return .logs(i < tokens.count ? tokens[i].text : nil)
    case "clipboard":
      if i < tokens.count, tokens[i].text.lowercased() == "set" {
        return .clipboard(set: tokens[(i + 1)...].map(\.text).joined(separator: " "))
      }
      return .clipboard(set: nil)
    case "resize":
      let (w, h) = try AreaSpec.size(try next("a size like 1280x800pt").text)
      return .resize(w, h)
    default:
      throw InspectError("unknown job \(verb)")
    }
  }

  static func positive(_ text: String, _ what: String) throws(InspectError) -> Double {
    guard let v = Double(text), v.isFinite, v > 0 else { throw InspectError("bad \(what) \(text)") }
    return v
  }

  /// The longest time the job may take, for the viewer's wait.
  public var expectedDuration: Double {
    switch self {
    case .capture(let c): Double((c.duration ?? c.maxDuration).microseconds) / 1_000_000 + 15
    case .waitIdle(_, let max), .waitFor(_, _, let max), .waitWindow(_, let max): Double(max.microseconds) / 1_000_000 + 5
    case .shot(let s): 10 + Double(max(s.at?.offset ?? 0, 0)) / 1_000_000
    default: 10
    }
  }
}
