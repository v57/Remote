// remote-cli --ios: drives an iPhone or iPad over USB or Wi-Fi through the device agent (Device/ in this repo), an
// XCUITest bundle that runs on the device and takes commands over the CoreDevice tunnel, as WebDriverAgent does.
//
//   remote-cli --ios <udid|name> start [--agent <file.xctestrun>]   runs the agent (xcodebuild test-without-building)
//   remote-cli --ios <udid|name> [options] [command ...]            the same verbs as against a Mac host
//   remote-cli --ios <udid|name> stop                               ends it (it also stops after 15 idle minutes)
#if os(macOS)
import Foundation
import Network

let deviceUsage = """
  usage: remote-cli --ios <udid|name> [options] [command ...]
         remote-cli --ios <udid|name> [options] --script <file|->
         remote-cli --ios <udid|name> start [--agent <file.xctestrun>] [--idle <s>]
         remote-cli --ios <udid|name> stop
         remote-cli --ios list

  Drives an iPhone or iPad (paired, in developer mode, unlocked) through the device agent: an XCUITest bundle built
  from Device/RemoteDevice.xcodeproj (Scripts/device-agent.sh) that listens on the device's CoreDevice tunnel
  address, so only this Mac reaches it, and takes a random token from `start`. `start` takes about 5 s; each
  command after that runs in a fraction of a second. The agent stops after `stop` or 15 minutes without a command.

  options:
    --script <file>   commands from a file (one per line, # comments; - reads stdin), after any given as arguments
    --timeout <s>     how long a step may take besides its own wait (default 60)
    --out <dir>       where shots go (default: a new folder in $TMPDIR/remote-cli)
    --agent <file>    start: the built .xctestrun (default: $REMOTE_DEVICE_AGENT, else Scripts/device-agent.sh's last)
    --idle <s>        start: seconds without a command before the agent stops (default 900)

  targets: "Label" or a bare word (an element's label, identifier or value: whole, then prefix, then anywhere, ignoring
  case; the app in front first, then SpringBoard, which holds system alerts and permission prompts), @3 (from the
  last elements), x y (0...1: fractions of the screen; above 1: points; or 120pt), all in the interface's orientation.

  commands:
    launch <bundle id> [argument ...]   (re)launch an app with launch arguments; later commands go to it
    activate <bundle id>                bring an app forward (launching it if needed) without relaunching
    app <bundle id>                     send later commands to this app without touching it
    terminate [bundle id]               quit an app (default: the current one)
    tap|click <target>                  doubletap|doubleclick <target>     longpress <target> [seconds]
    swipe up|down|left|right [at <target>] | swipe <target> <target>      a quick flick (keeps scrolling)
    drag <target> <target> [hold <s>]   press, hold, move, hold, release (reorders, sliders)
    scroll dy [dx] [at <target>]        a slow drag in points that stops where it ends (positive dy moves the
                                        content down, as on a Mac)
    type <text>                         into the focused field ("..." for edge spaces and \\n); arrives as a
                                        hardware keyboard's, so the software keyboard goes away
    tapkeys <text>                      the same by tapping the software keyboard's keys (shift and the number and
                                        symbol layers as needed): the keyboard stays up, for screen recordings
    key <name> [cmd shift option control] | key cmd+a   return tab escape space delete up down left right ...
    elements [system] [all]             @n role "label" id=… value=… x,y wxh pt (system: SpringBoard's; all:
                                        unnamed and off-screen ones too)
    waitfor [gone] <target> [max <dur>] until an element appears (or goes); default 10s
    shot [scale f] [> file.png]         the screen as a PNG (default scale 0.25 of its pixels)
    screenshot <file.png>               the screen at full resolution
    wait <seconds>                      home                     rotate portrait|upsidedown|left|right
    info                                device, system, screen size, orientation, the app commands go to
  """

/// One command line for the device agent: the request it sends, and where a picture goes.
struct DeviceCommand {
  var request: [String: Any]
  var wait: Double?
  var file: String?
  var scale: Double?

  init(parsing line: String) throws(Failure) {
    var tokens = try DeviceCommand.tokens(line)
    var file: String?
    if let arrow = tokens.lastIndex(where: { $0.text == ">" && !$0.quoted }) {
      guard arrow == tokens.count - 2 else { throw Failure("expected > file.png at the end") }
      file = (tokens[arrow + 1].text as NSString).expandingTildeInPath
      tokens.removeSubrange(arrow...)
    }
    guard let first = tokens.first else { throw Failure("empty command") }
    let verb = first.text.lowercased()
    var rest = Array(tokens.dropFirst())
    self.file = file
    func number(_ t: Token?, _ what: String) throws(Failure) -> Double {
      guard let t, let v = Double(t.text), v.isFinite else { throw Failure("bad \(what) \(t?.text ?? "(none)")") }
      return v
    }
    func duration(_ t: Token) throws(Failure) -> Double {
      var s = t.text.lowercased()
      var unit = 1.0
      if s.hasSuffix("ms") {
        s.removeLast(2)
        unit = 0.001
      } else if s.hasSuffix("s") {
        s.removeLast()
      }
      guard let v = Double(s), v >= 0, v.isFinite else { throw Failure("bad duration \(t.text)") }
      return v * unit
    }
    /// A target at the start of `rest`, taken off it.
    func target() throws(Failure) -> [String: Any] {
      guard let t = rest.first else { throw Failure("\(verb) needs a target") }
      if t.quoted || Double(t.text.replacingOccurrences(of: "pt", with: "")) == nil {
        rest.removeFirst()
        return ["label": t.text]
      }
      guard rest.count >= 2 else { throw Failure("a point needs x and y") }
      let xs = rest[0].text
      let ys = rest[1].text
      let points = xs.hasSuffix("pt") || ys.hasSuffix("pt")
      guard let x = Double(xs.replacingOccurrences(of: "pt", with: "")),
        let y = Double(ys.replacingOccurrences(of: "pt", with: "")), x.isFinite, y.isFinite, x >= 0, y >= 0
      else { throw Failure("bad point \(xs) \(ys)") }
      rest.removeFirst(2)
      let fraction = !points && x <= 1 && y <= 1
      return ["x": x, "y": y, "fraction": fraction]
    }
    func done() throws(Failure) {
      guard rest.isEmpty else { throw Failure("unexpected \(rest.map(\.text).joined(separator: " ")) after \(verb)") }
    }
    var r: [String: Any] = [:]
    switch verb {
    case "launch", "activate", "app":
      guard let id = rest.first?.text else { throw Failure("usage: \(verb) <bundle id>") }
      r = ["verb": verb, "bundle": id]
      if verb == "launch" { r["arguments"] = rest.dropFirst().map(\.text) } else {
        rest.removeFirst()
        try done()
      }
    case "terminate", "quit":
      r = ["verb": "terminate"]
      if let id = rest.first?.text { r["bundle"] = id }
    case "tap", "click", "doubletap", "doubleclick", "longpress":
      r = ["verb": verb == "click" ? "tap" : verb == "doubleclick" ? "doubletap" : verb, "target": try target()]
      if verb == "longpress", let t = rest.first {
        r["duration"] = try duration(t)
        rest.removeFirst()
      }
      try done()
    case "swipe":
      r = ["verb": "swipe"]
      if let d = rest.first?.text.lowercased(), ["up", "down", "left", "right"].contains(d), !rest[0].quoted {
        r["direction"] = d
        rest.removeFirst()
        if rest.first?.text.lowercased() == "at" {
          rest.removeFirst()
          r["target"] = try target()
        } else {
          r["target"] = ["x": 0.5, "y": 0.5, "fraction": true]
        }
      } else {
        r["target"] = try target()
        r["to"] = try target()
      }
      try done()
    case "drag":
      r = ["verb": "drag", "target": try target(), "to": try target()]
      if rest.first?.text.lowercased() == "hold", rest.count >= 2 {
        r["duration"] = try duration(rest[1])
        rest.removeFirst(2)
      }
      try done()
    case "scroll":
      r = ["verb": "scroll", "dy": try number(rest.first, "dy")]
      rest.removeFirst()
      if let t = rest.first, t.text.lowercased() != "at" {
        r["dx"] = try number(t, "dx")
        rest.removeFirst()
      }
      if rest.first?.text.lowercased() == "at" {
        rest.removeFirst()
        r["target"] = try target()
      }
      try done()
    case "type", "tapkeys":
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      guard trimmed.count > verb.count + 1 else { throw Failure("usage: type <text>") }
      var text = String(trimmed.dropFirst(verb.count + 1).drop(while: { $0 == " " || $0 == "\t" }))
      if text.count >= 2, text.hasPrefix("\""), text.hasSuffix("\"") { text = try Command.unescape(text) }
      r = ["verb": verb, "text": text]
    case "key":
      let words = rest.flatMap { $0.text.split(separator: "+").map(String.init) }
      let modifiers = ["cmd", "command", "shift", "option", "alt", "control", "ctrl"]
      guard let key = words.first(where: { !modifiers.contains($0.lowercased()) }) else {
        throw Failure("usage: key <name> [cmd shift option control]")
      }
      r = ["verb": "key", "key": key, "modifiers": words.filter { modifiers.contains($0.lowercased()) }]
    case "elements":
      r = ["verb": "elements"]
      for t in rest {
        switch t.text.lowercased() {
        case "system": r["system"] = true
        case "all": r["all"] = true
        default: throw Failure("usage: elements [system] [all]")
        }
      }
    case "waitfor":
      r = ["verb": "waitfor"]
      if rest.first?.text.lowercased() == "gone", !rest[0].quoted {
        r["gone"] = true
        rest.removeFirst()
      }
      guard let t = rest.first else { throw Failure("usage: waitfor [gone] <label> [max <dur>]") }
      r["target"] = ["label": t.text]
      rest.removeFirst()
      r["timeout"] = 10.0
      if rest.first?.text.lowercased() == "max", rest.count >= 2 {
        r["timeout"] = try duration(rest[1])
        rest.removeFirst(2)
      }
      try done()
    case "shot":
      var scale = 0.25
      if rest.first?.text.lowercased() == "scale", rest.count >= 2 {
        scale = try number(rest[1], "scale")
        rest.removeFirst(2)
      }
      guard scale > 0, scale <= 1 else { throw Failure("scale is 0...1") }
      try done()
      r = ["verb": "screenshot", "scale": scale]
      self.scale = scale
    case "screenshot":
      guard let t = rest.first else { throw Failure("usage: screenshot <file.png>") }
      r = ["verb": "screenshot", "scale": 1.0]
      self.file = (t.text as NSString).expandingTildeInPath
    case "wait":
      self.wait = try duration(rest.first ?? Token(text: "", quoted: false))
      r = [:]
    case "home", "info", "stop", "ping":
      try done()
      r = ["verb": verb]
    case "rotate":
      guard let o = rest.first?.text else { throw Failure("usage: rotate portrait|upsidedown|left|right") }
      r = ["verb": "rotate", "orientation": o]
    default:
      throw Failure("unknown command \(verb) (remote-cli --ios <device> --help lists them)")
    }
    request = r
  }

  struct Token {
    var text: String
    var quoted: Bool
  }

  /// Words, with "..." kept whole (backslash escapes inside).
  static func tokens(_ line: String) throws(Failure) -> [Token] {
    var out: [Token] = []
    var current = ""
    var inQuotes = false
    var quoted = false
    var escaping = false
    for c in line {
      if escaping {
        current.append(c == "n" ? "\n" : c == "t" ? "\t" : c)
        escaping = false
      } else if inQuotes, c == "\\" {
        escaping = true
      } else if c == "\"" {
        inQuotes.toggle()
        quoted = true
      } else if !inQuotes, c == " " || c == "\t" {
        if !current.isEmpty || quoted { out.append(Token(text: current, quoted: quoted)) }
        current = ""
        quoted = false
      } else {
        current.append(c)
      }
    }
    if inQuotes { throw Failure("unclosed quote") }
    if !current.isEmpty || quoted { out.append(Token(text: current, quoted: quoted)) }
    return out
  }
}

// MARK: - The device

struct DeviceInfo {
  var udid: String
  var name: String
  var tunnel: String?
  var tunnelState: String
  var transport: String
}

/// The devices CoreDevice knows (devicectl's JSON), physical ones only.
func listDevices() throws(Failure) -> [DeviceInfo] {
  let file = FileManager.default.temporaryDirectory.appendingPathComponent("remote-cli-devices-\(getpid()).json")
  defer { try? FileManager.default.removeItem(at: file) }
  _ = try run("/usr/bin/xcrun", ["devicectl", "list", "devices", "--json-output", file.path, "--quiet"])
  guard let data = try? Data(contentsOf: file),
    let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
    let devices = (json["result"] as? [String: Any])?["devices"] as? [[String: Any]]
  else { throw Failure("devicectl listed no devices") }
  return devices.compactMap { d in
    let hardware = d["hardwareProperties"] as? [String: Any] ?? [:]
    let connection = d["connectionProperties"] as? [String: Any] ?? [:]
    let properties = d["deviceProperties"] as? [String: Any] ?? [:]
    guard (hardware["reality"] as? String) == "physical", let udid = hardware["udid"] as? String else { return nil }
    return DeviceInfo(
      udid: udid, name: properties["name"] as? String ?? udid, tunnel: connection["tunnelIPAddress"] as? String,
      tunnelState: connection["tunnelState"] as? String ?? "?", transport: connection["transportType"] as? String ?? "?")
  }
}

/// Asks CoreDevice about one device, which brings its tunnel up when it had dropped (it does when idle), and
/// returns the device with its tunnel address.
func connectTunnel(_ device: DeviceInfo) throws(Failure) -> DeviceInfo {
  if device.tunnelState == "connected", device.tunnel != nil { return device }
  let file = FileManager.default.temporaryDirectory.appendingPathComponent("remote-cli-device-\(getpid()).json")
  defer { try? FileManager.default.removeItem(at: file) }
  _ = try? run(
    "/usr/bin/xcrun", ["devicectl", "device", "info", "details", "--device", device.udid, "--json-output", file.path, "--quiet"])
  guard let data = try? Data(contentsOf: file),
    let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
    let connection = (json["result"] as? [String: Any])?["connectionProperties"] as? [String: Any],
    let tunnel = connection["tunnelIPAddress"] as? String, connection["tunnelState"] as? String == "connected"
  else {
    throw Failure("\(device.name) has no CoreDevice tunnel (\(device.tunnelState)): unlock it, or reconnect it")
  }
  var d = device
  d.tunnel = tunnel
  d.tunnelState = "connected"
  return d
}

func findDevice(_ wanted: String) throws(Failure) -> DeviceInfo {
  let devices = try listDevices()
  if let d = devices.first(where: { $0.udid.caseInsensitiveCompare(wanted) == .orderedSame }) { return d }
  let named = devices.filter { $0.name.localizedCaseInsensitiveContains(wanted) }
  guard named.count == 1 else {
    throw Failure(
      named.isEmpty
        ? "no device \(wanted) (remote-cli --ios list)"
        : "\(wanted) matches \(named.map(\.name).joined(separator: ", ")): give its UDID")
  }
  return named[0]
}

@discardableResult
func run(_ tool: String, _ arguments: [String]) throws(Failure) -> String {
  let process = Process()
  process.executableURL = URL(fileURLWithPath: tool)
  process.arguments = arguments
  let pipe = Pipe()
  process.standardOutput = pipe
  process.standardError = FileHandle.nullDevice
  do { try process.run() } catch { throw Failure("can't run \(tool): \(error.localizedDescription)") }
  let data = pipe.fileHandleForReading.readDataToEndOfFile()
  process.waitUntilExit()
  guard process.terminationStatus == 0 else { throw Failure("\(tool) \(arguments.first ?? "") failed") }
  return String(decoding: data, as: UTF8.self)
}

/// What `start` leaves for later runs: where the agent listens and its token. Only this user can read it.
struct AgentSession: Codable {
  var udid: String
  var host: String
  var port: UInt16
  var token: String
  var pid: Int32
  var log: String

  static func url(_ udid: String) -> URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("dev.v57.remote.cli/devices/\(udid).json")
  }

  static func load(_ udid: String) -> AgentSession? {
    (try? Data(contentsOf: url(udid))).flatMap { try? JSONDecoder().decode(AgentSession.self, from: $0) }
  }

  func save() throws {
    let url = Self.url(udid)
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try JSONEncoder().encode(self).write(to: url, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
  }
}

// MARK: - The link

/// One TCP connection to the agent, a JSON line each way per request.
final class AgentLink: @unchecked Sendable {
  let connection: NWConnection
  let token: String
  private var buffer = Data()
  private let queue = DispatchQueue(label: "remote-cli.device")

  init(host: String, port: UInt16, token: String, timeout: Double) throws(Failure) {
    self.token = token
    connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
    let ready = DispatchSemaphore(value: 0)
    final class State: @unchecked Sendable { var error: String? }
    let state = State()
    connection.stateUpdateHandler = { s in
      switch s {
      case .ready: ready.signal()
      case .failed(let e), .waiting(let e):
        state.error = "\(e)"
        ready.signal()
      default: break
      }
    }
    connection.start(queue: queue)
    if ready.wait(timeout: .now() + timeout) == .timedOut { state.error = "timed out" }
    if let error = state.error {
      connection.cancel()
      throw Failure("no agent at [\(host)]:\(port): \(error)")
    }
    connection.stateUpdateHandler = nil
  }

  func close() { connection.cancel() }

  func send(_ request: [String: Any], timeout: Double) throws(Failure) -> [String: Any] {
    var request = request
    request["token"] = token
    guard var data = try? JSONSerialization.data(withJSONObject: request) else { throw Failure("bad request") }
    data.append(0x0A)
    connection.send(content: data, completion: .contentProcessed { _ in })
    let deadline = Date().addingTimeInterval(timeout)
    while true {
      if let newline = buffer.firstIndex(of: 0x0A) {
        let line = buffer[buffer.startIndex..<newline]
        buffer = Data(buffer[buffer.index(after: newline)...])
        guard let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
          throw Failure("bad answer from the agent")
        }
        return json
      }
      let got = DispatchSemaphore(value: 0)
      final class Chunk: @unchecked Sendable {
        var data: Data?
        var ended = false
      }
      let chunk = Chunk()
      connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 22) { data, _, complete, error in
        chunk.data = data
        chunk.ended = complete || error != nil
        got.signal()
      }
      let left = deadline.timeIntervalSinceNow
      if left <= 0 || got.wait(timeout: .now() + left) == .timedOut { throw Failure("the agent didn't answer in time") }
      if let d = chunk.data { buffer.append(d) }
      if chunk.ended, chunk.data?.isEmpty ?? true { throw Failure("the agent closed the connection") }
    }
  }
}

// MARK: - Running

func runDevice(_ arguments: [String]) -> Never {
  do throws(Failure) {
    try deviceMain(arguments)
    exit(0)
  } catch {
    complain(error.message)
    exit(error.code)
  }
}

func deviceMain(_ arguments: [String]) throws(Failure) {
  var rest = arguments[...]
  guard let wanted = rest.popFirst(), !wanted.hasPrefix("-") else {
    say(deviceUsage)
    if arguments.first == "--help" || arguments.first == "-h" { return }
    throw Failure("missing <udid|name>", code: 2)
  }
  if wanted == "list" {
    for d in try listDevices() {
      say("\(d.udid) \(quoted(d.name)) \(d.transport) tunnel=\(d.tunnel ?? "none") \(d.tunnelState)")
    }
    return
  }
  var lines: [String] = []
  var scripts: [String] = []
  var timeout = 60.0
  var out = FileManager.default.temporaryDirectory.appendingPathComponent("remote-cli")
    .appendingPathComponent("\(ProcessInfo.processInfo.processIdentifier)")
  var agent = ProcessInfo.processInfo.environment["REMOTE_DEVICE_AGENT"]
  var idle = 900.0
  func value(_ flag: String) throws(Failure) -> String {
    guard let v = rest.popFirst() else { throw Failure("\(flag) needs a value", code: 2) }
    return v
  }
  while let arg = rest.popFirst() {
    switch arg {
    case "-h", "--help":
      say(deviceUsage)
      return
    case "--script": scripts.append(try value(arg))
    case "--timeout": timeout = Double(try value(arg)) ?? 60
    case "--out": out = URL(fileURLWithPath: (try value(arg) as NSString).expandingTildeInPath)
    case "--agent": agent = try value(arg)
    case "--idle": idle = Double(try value(arg)) ?? 900
    case "--": lines.append(contentsOf: rest); rest = []
    default:
      if arg.hasPrefix("--") { throw Failure("unknown option \(arg)", code: 2) }
      lines.append(arg)
    }
  }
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
    lines += text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty && !$0.hasPrefix("#") }
  }

  if lines.first == "start" {
    try startAgent(wanted, agent: agent, idle: idle, timeout: max(timeout, 120))
    lines.removeFirst()
    if lines.isEmpty { return }
  }
  // Checked before connecting, so a typo fails at once.
  var commands: [(String, DeviceCommand)] = []
  for line in lines {
    do throws(Failure) {
      commands.append((line, try DeviceCommand(parsing: line)))
    } catch {
      throw Failure("\(line): \(error.message)", code: 2)
    }
  }
  guard !commands.isEmpty else { throw Failure("no commands (remote-cli --ios <device> --help)", code: 2) }
  let (session, link) = try connectAgent(wanted, timeout: 5)
  defer { link.close() }
  for (line, command) in commands {
    if let wait = command.wait {
      Thread.sleep(forTimeInterval: wait)
      say("ok \(line)")
      continue
    }
    let started = Date()
    let extra = (command.request["timeout"] as? Double) ?? 0
    let answer: [String: Any]
    do throws(Failure) {
      answer = try link.send(command.request, timeout: timeout + extra)
    } catch {
      throw Failure("\(line): \(error.message)")
    }
    let took = String(format: "%.2fs", Date().timeIntervalSince(started))
    guard answer["ok"] as? Bool == true else {
      throw Failure("\(line): \(answer["error"] as? String ?? "failed")")
    }
    if let elements = answer["elements"] as? [[String: Any]] {
      say("ok \(line) \(elements.count) elements (\(took))")
      for (n, e) in elements.enumerated() { say(elementLine(n, e)) }
    } else if let png = answer["png"] as? String, let data = Data(base64Encoded: png) {
      let url: URL
      if let file = command.file {
        url = URL(fileURLWithPath: file)
      } else {
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        url = out.appendingPathComponent(String(format: "shot-%03d.png", nextShot()))
      }
      do { try data.write(to: url) } catch { throw Failure("can't write \(url.path)") }
      say("ok \(line) (\(took))")
      say("file \(url.path)")
    } else if let info = answer["info"] as? [String: String] {
      say("ok \(line) (\(took))")
      for key in info.keys.sorted() { say("  \(key): \(info[key]!)") }
    } else {
      let message = answer["message"] as? String
      say("ok \(line)\(message.map { " → \($0)" } ?? "") (\(took))")
    }
    if command.request["verb"] as? String == "stop" {
      waitForExit(session.pid)
      try? FileManager.default.removeItem(at: AgentSession.url(session.udid))
    }
  }
}

nonisolated(unsafe) var shotCount = 0
func nextShot() -> Int {
  shotCount += 1
  return shotCount
}

func elementLine(_ n: Int, _ e: [String: Any]) -> String {
  func num(_ k: String) -> String {
    let v = (e[k] as? Double) ?? 0
    return v == v.rounded() ? String(Int(v)) : String(format: "%.1f", v)
  }
  var line = "@\(n) \(e["role"] as? String ?? "?")"
  if let label = e["label"] as? String, !label.isEmpty { line += " " + quoted(label) }
  if let id = e["identifier"] as? String, !id.isEmpty, id != e["label"] as? String { line += " id=" + quoted(id) }
  if let value = e["value"] as? String, !value.isEmpty {
    line += " value=" + quoted(String(value.replacingOccurrences(of: "\n", with: " ").prefix(80)))
  }
  line += " \(num("x")),\(num("y")) \(num("width"))x\(num("height")) pt"
  if e["enabled"] as? Bool == false { line += " disabled" }
  if e["selected"] as? Bool == true { line += " selected" }
  if e["focused"] as? Bool == true { line += " focused" }
  return line
}

/// The running agent for this device: the saved session, reached again at the device's current tunnel address
/// when the saved one doesn't answer (the tunnel comes back with a new address after a reconnect).
func connectAgent(_ wanted: String, timeout: Double) throws(Failure) -> (AgentSession, AgentLink) {
  let isUDID = wanted.count >= 24 && wanted.allSatisfy { $0.isHexDigit || $0 == "-" }
  var udid = wanted
  if !isUDID { udid = try findDevice(wanted).udid }
  guard var session = AgentSession.load(udid) else {
    throw Failure("no agent running on \(wanted): remote-cli --ios \(wanted) start")
  }
  if let link = try? AgentLink(host: session.host, port: session.port, token: session.token, timeout: timeout) {
    return (session, link)
  }
  let device = try connectTunnel(try findDevice(udid))
  guard let tunnel = device.tunnel, tunnel != session.host else {
    throw Failure("the agent on \(wanted) doesn't answer: remote-cli --ios \(wanted) start (log: \(session.log))")
  }
  session.host = tunnel
  let link = try AgentLink(host: tunnel, port: session.port, token: session.token, timeout: timeout)
  try? session.save()
  return (session, link)
}

func waitForExit(_ pid: Int32) {
  guard pid > 0 else { return }
  let deadline = Date().addingTimeInterval(15)
  while kill(pid, 0) == 0, Date() < deadline { Thread.sleep(forTimeInterval: 0.2) }
  if kill(pid, 0) == 0 { kill(pid, SIGINT) }
}

/// The agent `Scripts/device-agent.sh` built last.
func newestAgentBuild() -> String? {
  let file = AgentSession.url("agent").deletingLastPathComponent().appendingPathComponent("agent.xctestrun.path")
  guard let path = try? String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
    FileManager.default.fileExists(atPath: path)
  else { return nil }
  return path
}

func startAgent(_ wanted: String, agent: String?, idle: Double, timeout: Double) throws(Failure) {
  let device = try connectTunnel(try findDevice(wanted))
  if let session = AgentSession.load(device.udid),
    let link = try? AgentLink(host: device.tunnel ?? session.host, port: session.port, token: session.token, timeout: 3)
  {
    defer { link.close() }
    if (try? link.send(["verb": "ping"], timeout: 5))?["ok"] as? Bool == true {
      say("ok start → already running on \(device.name)")
      return
    }
  }
  guard let tunnel = device.tunnel else { throw Failure("\(device.name) has no CoreDevice tunnel") }
  guard let xctestrun = agent ?? newestAgentBuild() else {
    throw Failure("no agent build: Scripts/device-agent.sh (or --agent <file.xctestrun>)")
  }
  // The build folder the .xctestrun is in (<derived data>/Build/Products/x.xctestrun), for xcodebuild's results.
  let derived = URL(fileURLWithPath: xctestrun).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().path
  var bytes = [UInt8](repeating: 0, count: 24)
  guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
    throw Failure("no random token")
  }
  let token = bytes.map { String(format: "%02x", $0) }.joined()
  let logDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("remote-cli/devices")
  try? FileManager.default.createDirectory(at: logDirectory, withIntermediateDirectories: true)
  let log = logDirectory.appendingPathComponent("\(device.udid).log").path
  let port: UInt16 = 47980
  // Detached from this run (nohup, its own process group), so it outlives it; the token travels in the
  // environment (xcodebuild hands TEST_RUNNER_* to the runner), never on a command line.
  let script = """
    exec nohup /usr/bin/xcrun xcodebuild test-without-building -xctestrun "$XCTESTRUN" \
      -destination "id=$UDID" -derivedDataPath "$DERIVED" > "$LOG" 2>&1 < /dev/null
    """
  let process = Process()
  process.executableURL = URL(fileURLWithPath: "/bin/sh")
  process.arguments = ["-c", script]
  var environment = ProcessInfo.processInfo.environment
  environment["XCTESTRUN"] = xctestrun
  environment["UDID"] = device.udid
  environment["DERIVED"] = derived
  environment["LOG"] = log
  environment["TEST_RUNNER_REMOTE_AGENT_TOKEN"] = token
  environment["TEST_RUNNER_REMOTE_AGENT_HOST"] = tunnel
  environment["TEST_RUNNER_REMOTE_AGENT_PORT"] = "\(port)"
  environment["TEST_RUNNER_REMOTE_AGENT_IDLE"] = "\(Int(idle))"
  process.environment = environment
  process.standardInput = FileHandle.nullDevice
  process.standardOutput = FileHandle.nullDevice
  process.standardError = FileHandle.nullDevice
  do { try process.run() } catch { throw Failure("can't run xcodebuild: \(error.localizedDescription)") }
  setpgid(process.processIdentifier, process.processIdentifier)
  let session = AgentSession(
    udid: device.udid, host: tunnel, port: port, token: token, pid: process.processIdentifier, log: log)
  do { try session.save() } catch { throw Failure("can't save the agent's session: \(error.localizedDescription)") }
  let started = Date()
  while Date().timeIntervalSince(started) < timeout {
    if !process.isRunning {
      throw Failure("the agent stopped (\(process.terminationStatus)): see \(log)")
    }
    if let link = try? AgentLink(host: tunnel, port: port, token: token, timeout: 1) {
      defer { link.close() }
      if (try? link.send(["verb": "ping"], timeout: 5))?["ok"] as? Bool == true {
        say(String(format: "ok start → agent on %@ (%@, %.1fs)", device.name, device.transport, Date().timeIntervalSince(started)))
        return
      }
    }
    Thread.sleep(forTimeInterval: 0.5)
  }
  kill(process.processIdentifier, SIGINT)
  throw Failure("the agent didn't start in \(Int(timeout)) s: see \(log)")
}
#endif
