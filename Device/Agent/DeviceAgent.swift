import UIKit
import XCTest

/// remote-cli's device agent: one UI test that never ends on its own, serving requests from the Mac (`AgentServer`)
/// until it's told to stop or nothing comes for a while. It drives any installed app through
/// `XCUIApplication(bundleIdentifier:)`, and SpringBoard for the home screen and system alerts.
///
/// Configured through the test runner's environment (xcodebuild passes `TEST_RUNNER_<name>` on as `<name>`):
/// `REMOTE_AGENT_TOKEN` (required: every request carries it), `REMOTE_AGENT_PORT` (default 47980),
/// `REMOTE_AGENT_HOST` (the device's CoreDevice tunnel address, so only the paired Mac reaches the listener) and
/// `REMOTE_AGENT_IDLE` (seconds without a request before it stops, default 900).
final class DeviceAgent: XCTestCase {
  /// The failure XCTest reported during the current request (an element without keyboard focus, say): it goes back
  /// to the Mac as that request's error, and isn't recorded, so the test (and the agent) carries on.
  nonisolated(unsafe) var issue: String?

  override func record(_ issue: XCTIssue) {
    self.issue = (self.issue.map { $0 + "; " } ?? "") + issue.compactDescription
  }

  @MainActor
  func testServe() throws {
    continueAfterFailure = true
    let environment = ProcessInfo.processInfo.environment
    guard let token = environment["REMOTE_AGENT_TOKEN"], token.count >= 16 else {
      XCTFail("REMOTE_AGENT_TOKEN is missing or short: start the agent with remote-cli --ios <device> start")
      return
    }
    let port = UInt16(environment["REMOTE_AGENT_PORT"] ?? "") ?? 47980
    let idle = Double(environment["REMOTE_AGENT_IDLE"] ?? "") ?? 900
    let server = AgentServer(token: token, localHost: environment["REMOTE_AGENT_HOST"])
    try server.start(port: port)
    defer { server.stop() }
    print("remote-device-agent listening on \(environment["REMOTE_AGENT_HOST"] ?? "*") port \(port)")

    // A process that doesn't answer accessibility (Siri, at times) held every SpringBoard query for a minute.
    let timeout = Double(environment["REMOTE_AGENT_AX_TIMEOUT"] ?? "") ?? 1
    print("remote-device-agent accessibility timeout \(timeout) s: \(XCTPrivate.setAccessibilityTimeout(timeout) ? "set" : "not available")")
    print("remote-device-agent idle waits: \(XCTPrivate.skipQuiescence() ? "off" : "on (not available)")")
    print("remote-device-agent touches: \(XCTPrivate.available ? "event synthesizer" : "XCUICoordinate")")
    let agent = Agent()
    var last = Date()
    while !agent.stopped {
      if let job = server.next() {
        var response: AgentResponse
        issue = nil
        do {
          response = try agent.handle(job.request)
        } catch {
          response = AgentResponse(ok: false, error: "\(error)")
        }
        if let issue {
          response = AgentResponse(ok: false, error: String(issue.prefix(300)))
        }
        job.reply(response)
        last = Date()
      } else {
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        if Date().timeIntervalSince(last) > idle {
          print("remote-device-agent idle for \(Int(idle)) s: stopping")
          break
        }
      }
    }
    // Let the last reply leave before the runner goes.
    RunLoop.current.run(until: Date().addingTimeInterval(0.3))
  }
}

struct AgentError: Error, CustomStringConvertible {
  var description: String
  init(_ description: String) { self.description = description }
}

@MainActor
final class Agent {
  static let springboardID = "com.apple.springboard"
  let springboard = XCUIApplication(bundleIdentifier: Agent.springboardID)
  /// The app commands go to: the last one launched, activated or picked with `app`.
  var app: XCUIApplication
  var bundle: String
  /// The last `elements` listing, for `@n`.
  var listed: [AgentElement] = []
  var stopped = false
  var request: AgentRequest?

  init() {
    app = springboard
    bundle = Agent.springboardID
  }

  func handle(_ r: AgentRequest) throws -> AgentResponse {
    request = r
    switch r.verb {
    case "ping":
      return AgentResponse(message: "pong")
    case "stop":
      stopped = true
      return AgentResponse(message: "stopping")
    case "info":
      return AgentResponse(info: info())
    case "launch", "activate", "app":
      guard let id = r.bundle, !id.isEmpty else { throw AgentError("\(r.verb) needs a bundle id") }
      let target = id == Agent.springboardID ? springboard : XCUIApplication(bundleIdentifier: id)
      app = target
      bundle = id
      listed = []
      if r.verb == "launch" {
        target.launchArguments = r.arguments ?? []
        target.launchEnvironment = r.environment ?? [:]
        target.launch()
      } else if r.verb == "activate" {
        target.activate()
      }
      return AgentResponse(message: "\(id) \(stateName(target.state))")
    case "terminate":
      let id = r.bundle ?? bundle
      XCUIApplication(bundleIdentifier: id).terminate()
      return AgentResponse(message: id)
    case "home":
      XCUIDevice.shared.press(.home)
      return AgentResponse()
    case "rotate":
      let o: UIDeviceOrientation =
        switch (r.orientation ?? "").lowercased() {
        case "portrait": .portrait
        case "upsidedown", "portraitupsidedown": .portraitUpsideDown
        case "landscape", "left", "landscapeleft": .landscapeLeft
        case "right", "landscaperight": .landscapeRight
        default: throw AgentError("rotate portrait|upsidedown|left|right")
        }
      XCUIDevice.shared.orientation = o
      return AgentResponse(message: orientationName(XCUIDevice.shared.orientation))
    case "elements":
      let source = r.system == true ? springboard : foreground()
      listed = try elements(of: source, all: r.all == true)
      return AgentResponse(elements: listed)
    case "tap", "doubletap", "longpress":
      guard let target = r.target else { throw AgentError("\(r.verb) needs a point or an element") }
      let (p, what) = try resolve(target)
      switch r.verb {
      case "doubletap":
        try touch([.init(down: p, up: 0.05), .init(down: p, start: 0.15, up: 0.2)]) { $0.doubleTap() }
      case "longpress":
        let d = r.duration ?? 1
        try touch([.init(down: p, up: d)]) { $0.press(forDuration: d) }
      default:
        try touch([.init(down: p, up: 0.05)]) { $0.tap() }
      }
      return AgentResponse(message: "\(what) \(Int(p.x)),\(Int(p.y))")
    case "drag", "swipe":
      guard let from = r.target else { throw AgentError("\(r.verb) needs a start") }
      let (a, _) = try resolve(from)
      var b: CGPoint
      if let to = r.to {
        b = try resolve(to).0
      } else {
        let size = screenSize()
        let reach = min(size.width, size.height) / 3
        switch (r.direction ?? "").lowercased() {
        case "up": b = CGPoint(x: a.x, y: a.y - reach)
        case "down": b = CGPoint(x: a.x, y: a.y + reach)
        case "left": b = CGPoint(x: a.x - reach, y: a.y)
        case "right": b = CGPoint(x: a.x + reach, y: a.y)
        default: throw AgentError("swipe up|down|left|right or swipe <from> <to>")
        }
      }
      if r.verb == "swipe" {
        // A quick flick: the content keeps going, as a finger's swipe does.
        try touch([Self.path(from: a, to: b, hold: 0.02, over: 0.12, rest: 0)]) {
          $0.press(forDuration: 0.02, thenDragTo: coordinate(b), withVelocity: XCUIGestureVelocity(2500), thenHoldForDuration: 0)
        }
      } else {
        // Pick up, move, hold, let go: reorders, sliders, drag and drop.
        let hold = r.duration ?? 0.6
        try touch([Self.path(from: a, to: b, hold: hold, over: 0.5, rest: 0.3)]) {
          $0.press(forDuration: hold, thenDragTo: coordinate(b), withVelocity: XCUIGestureVelocity(600), thenHoldForDuration: 0.3)
        }
      }
      return AgentResponse(message: "\(Int(a.x)),\(Int(a.y)) → \(Int(b.x)),\(Int(b.y))")
    case "scroll":
      // Positive dy moves the content down (the finger moves down), as remote-cli's scroll on a Mac.
      let size = screenSize()
      let a = try r.target.map { try resolve($0).0 } ?? CGPoint(x: size.width / 2, y: size.height / 2)
      let b = CGPoint(x: a.x + (r.dx ?? 0), y: a.y + (r.dy ?? 0))
      // Slow, with a hold at the end, so the content stops where the finger does.
      let over = max(0.2, hypot(b.x - a.x, b.y - a.y) / 800)
      try touch([Self.path(from: a, to: b, hold: 0.05, over: over, rest: 0.25)]) {
        $0.press(forDuration: 0.05, thenDragTo: coordinate(b), withVelocity: XCUIGestureVelocity(800), thenHoldForDuration: 0.25)
      }
      return AgentResponse(message: "\(Int(a.x)),\(Int(a.y)) → \(Int(b.x)),\(Int(b.y))")
    case "type":
      if let target = r.target {
        let (p, _) = try resolve(target)
        try touch([.init(down: p, up: 0.05)]) { $0.tap() }
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
      }
      foreground().typeText(r.text ?? "")
      return AgentResponse()
    case "tapkeys":
      try tapKeys(r.text ?? "")
      return AgentResponse()
    case "key":
      guard let name = r.key else { throw AgentError("key needs a name") }
      let key = try keyString(name)
      let flags = try modifierFlags(r.modifiers ?? [])
      // The software keyboard takes these as text; typeKey's hardware keys don't reach every field (a delete in a
      // SwiftUI search field did nothing).
      let typed: [String: String] = [
        XCUIKeyboardKey.delete.rawValue: XCUIKeyboardKey.delete.rawValue, XCUIKeyboardKey.return.rawValue: "\n",
        XCUIKeyboardKey.tab.rawValue: "\t", XCUIKeyboardKey.space.rawValue: " ",
      ]
      if flags.isEmpty, let text = typed[key] ?? (key.count == 1 ? key : nil) {
        foreground().typeText(text)
      } else {
        foreground().typeKey(key, modifierFlags: flags)
      }
      return AgentResponse()
    case "waitfor":
      guard let label = r.target?.label else { throw AgentError("waitfor needs an element") }
      let deadline = Date().addingTimeInterval(r.timeout ?? 10)
      let gone = r.gone == true
      while true {
        let found = (try? find(label, in: foreground(), system: r.system ?? true)) != nil
        if found != gone { return AgentResponse(message: gone ? "gone" : "found") }
        if Date() > deadline { throw AgentError("timed out waiting for \(gone ? "\"\(label)\" to go" : "\"\(label)\"")") }
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
      }
    case "screenshot":
      let shot = XCUIScreen.main.screenshot()
      let scale = r.scale ?? 1
      var data = shot.pngRepresentation
      if scale > 0, scale < 1 {
        let image = shot.image
        let size = CGSize(
          width: (image.size.width * image.scale * scale).rounded(),
          height: (image.size.height * image.scale * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        data = UIGraphicsImageRenderer(size: size, format: format).pngData { _ in
          image.draw(in: CGRect(origin: .zero, size: size))
        }
      }
      return AgentResponse(png: data.base64EncodedString())
    default:
      throw AgentError("unknown verb \(r.verb)")
    }
  }

  // MARK: - Apps and the screen

  /// The app commands go to when it's in front, otherwise SpringBoard (the home screen, or after `home`).
  /// Types `text` by tapping the software keyboard's keys, as a person does, so the keyboard stays up and shows each
  /// key going down (a screen recording looks typed). `typeText` and the synthesizer's text events arrive as a
  /// hardware keyboard's, which hides the software keyboard until a field is tapped again. Shift and the number and
  /// symbol layers are switched as needed: the keys' labels follow the shift (`Q` when it's on) and the layer.
  func tapKeys(_ text: String) throws {
    var keys: [String: CGRect] = [:]
    var stale = true
    func load() throws {
      keys = [:]
      let keyboard = foreground().keyboards.firstMatch
      guard keyboard.exists else { throw AgentError("no software keyboard: tap the field first") }
      func walk(_ s: any XCUIElementSnapshot) {
        if s.elementType == .key || s.elementType == .button, !s.frame.isEmpty {
          if !s.label.isEmpty, keys[s.label] == nil { keys[s.label] = s.frame }
          if !s.identifier.isEmpty { keys["#" + s.identifier] = s.frame }
        }
        s.children.forEach(walk)
      }
      walk(try keyboard.snapshot())
      stale = false
    }
    // Keys go down in runs, one synthesized event each (an event per key took 0.6 s): 90 ms apart, 50 ms down.
    var run: [CGPoint] = []
    func flush() throws {
      guard !run.isEmpty else { return }
      let taps = run.enumerated().map { i, p in XCTPrivate.Touch(down: p, start: Double(i) * 0.09, up: Double(i) * 0.09 + 0.05) }
      let points = run
      run = []
      try touch(taps) { _ in points.forEach { coordinate($0).tap() } }
      RunLoop.current.run(until: Date().addingTimeInterval(0.08))
    }
    func press(_ frame: CGRect) throws {
      run.append(CGPoint(x: frame.midX, y: frame.midY))
    }
    func key(for c: Character) -> CGRect? {
      switch c {
      case " ": keys["space"]
      case "\n", "\r": keys["#Return"] ?? keys["return"]
      case "&": keys["ampersand"] ?? keys["&"]
      default: keys[String(c)]
      }
    }
    var shifted: Bool { keys.keys.contains { $0.count == 1 && $0.first!.isUppercase } }
    var letters: Bool { keys.keys.contains { $0.count == 1 && $0.first!.isLetter && $0.first!.isASCII } }
    var previous: Character?
    for c in text {
      defer { previous = c }
      var switches = 0
      while true {
        if stale {
          try flush()
          try load()
        }
        if let frame = key(for: c) {
          let wasShifted = shifted
          try press(frame)
          // A plain lowercase letter leaves the layout as it was; anything else may change it (shift goes off,
          // autocapitalisation comes on after a sentence, the number layer returns to letters after a space).
          // A space after a word keeps it too, unless it ends a sentence or leaves the number layer.
          let plain = c.isLetter && c.isLowercase && !wasShifted
          let wordSpace = c == " " && letters && !wasShifted && !(previous.map { ".!?\n".contains($0) } ?? true)
          if !plain && !wordSpace { stale = true }
          break
        }
        switches += 1
        guard switches <= 4 else { throw AgentError("no key types \(String(reflecting: String(c))) on this keyboard") }
        // Not on this layer: shift for the other case, else the number layer, then its symbols, then back.
        let other = c.isUppercase ? c.lowercased() : c.uppercased()
        let next: CGRect?
        if c.isLetter, letters {
          next = keys[other] != nil ? keys["shift"] : nil
        } else if c.isLetter {
          next = keys["#more"]
        } else if letters {
          next = keys["#more"]
        } else {
          next = keys["symbols"] ?? keys["numbers"]
        }
        guard let next else { throw AgentError("no key types \(String(reflecting: String(c))) on this keyboard") }
        try press(next)
        stale = true
      }
    }
    try flush()
  }

  func foreground() -> XCUIApplication {
    if bundle != Agent.springboardID, app.state == .runningForeground { return app }
    return springboard
  }

  /// The screen in points, in the interface's orientation (no accessibility query: SpringBoard's can take long).
  func screenSize() -> CGSize {
    let fixed = UIScreen.main.fixedCoordinateSpace.bounds.size
    return XCTPrivate.interfaceOrientation(of: foreground()) >= UIInterfaceOrientation.landscapeLeft.rawValue
      ? CGSize(width: fixed.height, height: fixed.width) : fixed
  }

  /// A point on the screen through the front app's frame: the public way, when the synthesizer isn't there.
  /// The offset is in the app's orientation, as element frames are.
  func coordinate(_ p: CGPoint) -> XCUICoordinate {
    foreground().coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0)).withOffset(CGVector(dx: p.x, dy: p.y))
  }

  /// Touches through the event synthesizer (points alone, nothing to resolve), or `fallback` on a coordinate at
  /// the first touch's point. Element frames and the points given are in the interface's orientation; the
  /// synthesizer takes the screen's own portrait points (passed with the portrait orientation: in landscape it
  /// put touches elsewhere), so they're turned here.
  func touch(_ touches: [XCTPrivate.Touch], fallback: (XCUICoordinate) -> Void) throws {
    if request?.coordinates != true {
      let interface = request?.interface ?? XCTPrivate.interfaceOrientation(of: foreground())
      let portrait = UIScreen.main.fixedCoordinateSpace.bounds.size
      func turn(_ p: CGPoint) -> CGPoint {
        switch UIInterfaceOrientation(rawValue: interface) ?? .portrait {
        case .landscapeLeft: CGPoint(x: p.y, y: portrait.height - p.x)
        case .landscapeRight: CGPoint(x: portrait.width - p.y, y: p.x)
        case .portraitUpsideDown: CGPoint(x: portrait.width - p.x, y: portrait.height - p.y)
        default: p
        }
      }
      let turned = touches.map { t in
        var t = t
        t.down = turn(t.down)
        t.moves = t.moves.map { (turn($0.point), $0.at) }
        return t
      }
      if try XCTPrivate.perform(turned, orientation: UIInterfaceOrientation.portrait.rawValue) { return }
    }
    fallback(coordinate(touches[0].down))
  }

  /// Down at `a`, held `hold`, moved to `b` over `over` seconds in steps, held `rest`, up.
  static func path(from a: CGPoint, to b: CGPoint, hold: Double, over: Double, rest: Double) -> XCTPrivate.Touch {
    let steps = max(2, Int(over / 0.016))
    var moves: [(point: CGPoint, at: Double)] = [(a, hold)]
    for i in 1...steps {
      let t = Double(i) / Double(steps)
      moves.append((CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t), hold + over * t))
    }
    return XCTPrivate.Touch(down: a, moves: moves, up: hold + over + rest)
  }

  func info() -> [String: String] {
    let size = screenSize()
    let device = UIDevice.current
    return [
      "device": device.name, "model": device.model, "system": "\(device.systemName) \(device.systemVersion)",
      "screen": "\(Int(size.width))x\(Int(size.height)) pt",
      "scale": "\(UIScreen.main.scale)",
      "orientation": orientationName(XCUIDevice.shared.orientation),
      "interface": "\(XCTPrivate.interfaceOrientation(of: foreground()))",
      "app": bundle, "state": stateName(app.state),
      "front": foreground() === springboard ? Agent.springboardID : bundle,
    ]
  }

  // MARK: - Elements

  func resolve(_ point: AgentPoint) throws -> (CGPoint, String) {
    if let label = point.label {
      let e = try find(label, in: foreground(), system: true)
      return (CGPoint(x: e.x + e.width / 2, y: e.y + e.height / 2), "\(e.role) \"\(e.label)\"")
    }
    guard var x = point.x, var y = point.y else { throw AgentError("a point needs x and y, or a label") }
    if point.fraction == true {
      let size = screenSize()
      x *= size.width
      y *= size.height
    }
    return (CGPoint(x: x, y: y), "point")
  }

  /// An element by `@n` (the last listing) or by label, identifier or value: whole first, then as a prefix, then
  /// anywhere, ignoring case, interactive elements winning a tie (as the Mac host's jobs match them). The app in
  /// front is searched first, then SpringBoard, which holds system alerts and permission prompts.
  func find(_ reference: String, in source: XCUIApplication, system: Bool) throws -> AgentElement {
    if reference.hasPrefix("@"), let n = Int(reference.dropFirst()) {
      guard listed.indices.contains(n) else { throw AgentError("no element @\(n) (the last listing had \(listed.count))") }
      return listed[n]
    }
    // `system:Allow` looks in SpringBoard alone: an alert over an app whose own elements match too.
    var reference = reference
    var sources = [source]
    if reference.lowercased().hasPrefix("system:") {
      reference = String(reference.dropFirst("system:".count))
      sources = [springboard]
    } else if system, source !== springboard {
      sources.append(springboard)
    }
    for source in sources {
      let candidates = try elements(of: source, all: false)
      if let e = Self.match(reference, in: candidates) { return e }
    }
    throw AgentError("no element \"\(reference)\"")
  }

  static let interactive: Set<String> = [
    "button", "cell", "textfield", "securefield", "searchfield", "switch", "toggle", "slider", "link", "tab",
    "segment", "menuitem", "key", "icon", "stepper", "picker", "datepicker", "textview",
  ]

  static func match(_ reference: String, in elements: [AgentElement]) -> AgentElement? {
    // Curly quotes match straight ones: alerts say “Don’t Allow”.
    func plain(_ s: String) -> String {
      s.lowercased().replacingOccurrences(of: "\u{2019}", with: "'").replacingOccurrences(of: "\u{2018}", with: "'")
        .replacingOccurrences(of: "\u{201C}", with: "\"").replacingOccurrences(of: "\u{201D}", with: "\"")
    }
    let wanted = plain(reference)
    let tests: [(AgentElement) -> Bool] = [
      { plain($0.label) == wanted || $0.identifier.lowercased() == wanted },
      { plain($0.label).hasPrefix(wanted) },
      { plain($0.label).contains(wanted) || plain($0.value).contains(wanted) },
    ]
    for test in tests {
      let found = elements.filter(test)
      if let best = found.first(where: { interactive.contains($0.role) }) ?? found.first { return best }
    }
    return nil
  }

  /// The on-screen elements worth naming, depth first: anything with a label, identifier or value, and
  /// interactive elements without one. `all` keeps everything, off-screen and unnamed too.
  func elements(of source: XCUIApplication, all: Bool) throws -> [AgentElement] {
    let root = try source.snapshot()
    let screen = CGRect(origin: .zero, size: screenSize())
    // SpringBoard (alerts, the home screen) answers in the screen's portrait points while apps answer in the
    // interface's: turn its frames, so every point given and listed is in the interface's orientation.
    let portrait = UIScreen.main.fixedCoordinateSpace.bounds.size
    let turn: UIInterfaceOrientation? =
      source === springboard ? UIInterfaceOrientation(rawValue: XCTPrivate.interfaceOrientation(of: foreground())) : nil
    func place(_ f: CGRect) -> CGRect {
      switch turn {
      case .landscapeLeft?: CGRect(x: portrait.height - f.maxY, y: f.minX, width: f.height, height: f.width)
      case .landscapeRight?: CGRect(x: f.minY, y: portrait.width - f.maxX, width: f.height, height: f.width)
      default: f
      }
    }
    var out: [AgentElement] = []
    func walk(_ s: any XCUIElementSnapshot, depth: Int, parent: AgentElement?) {
      let role = roleName(s.elementType)
      let value = (s.value as? String) ?? (s.value as? NSNumber)?.stringValue ?? ""
      let frame = place(s.frame)
      let e = AgentElement(
        role: role, label: s.label, value: value, identifier: s.identifier, x: frame.minX, y: frame.minY,
        width: frame.width, height: frame.height, depth: depth, enabled: s.isEnabled, selected: s.isSelected,
        focused: s.hasFocus)
      let named = !s.label.isEmpty || !s.identifier.isEmpty || !value.isEmpty
      let visible = !frame.isEmpty && frame.intersects(screen)
      // A child repeating its parent (a cell's text) adds nothing.
      let repeats = parent.map { $0.label == e.label && $0.x == e.x && $0.y == e.y && $0.width == e.width } ?? false
      var kept = parent
      if all || (visible && !repeats && (named || Self.interactive.contains(role))) {
        if s.elementType != .application || all {
          out.append(e)
          kept = e
        }
      }
      for child in s.children { walk(child, depth: depth + 1, parent: kept) }
    }
    walk(root, depth: 0, parent: nil)
    return out
  }

  // MARK: - Names

  func roleName(_ t: XCUIElement.ElementType) -> String {
    switch t {
    case .application: "application"
    case .window: "window"
    case .button: "button"
    case .staticText: "text"
    case .textField: "textfield"
    case .secureTextField: "securefield"
    case .searchField: "searchfield"
    case .textView: "textview"
    case .cell: "cell"
    case .table: "table"
    case .collectionView: "collection"
    case .scrollView: "scrollview"
    case .switch: "switch"
    case .toggle: "toggle"
    case .slider: "slider"
    case .stepper: "stepper"
    case .link: "link"
    case .image: "image"
    case .icon: "icon"
    case .navigationBar: "navbar"
    case .tabBar: "tabbar"
    case .tab: "tab"
    case .toolbar: "toolbar"
    case .statusBar: "statusbar"
    case .segmentedControl: "segmented"
    case .picker: "picker"
    case .pickerWheel: "pickerwheel"
    case .datePicker: "datepicker"
    case .alert: "alert"
    case .sheet: "sheet"
    case .menu: "menu"
    case .menuItem: "menuitem"
    case .keyboard: "keyboard"
    case .key: "key"
    case .webView: "webview"
    case .progressIndicator: "progress"
    case .activityIndicator: "activity"
    case .pageIndicator: "pageindicator"
    case .group: "group"
    case .other: "other"
    default: "type\(t.rawValue)"
    }
  }

  func stateName(_ s: XCUIApplication.State) -> String {
    switch s {
    case .notRunning: "not-running"
    case .runningBackgroundSuspended: "suspended"
    case .runningBackground: "background"
    case .runningForeground: "foreground"
    default: "unknown"
    }
  }

  func orientationName(_ o: UIDeviceOrientation) -> String {
    switch o {
    case .portrait: "portrait"
    case .portraitUpsideDown: "upsidedown"
    case .landscapeLeft: "left"
    case .landscapeRight: "right"
    case .faceUp: "faceup"
    case .faceDown: "facedown"
    default: "unknown"
    }
  }

  func keyString(_ name: String) throws -> String {
    let lower = name.lowercased()
    let keys: [String: XCUIKeyboardKey] = [
      "return": .return, "enter": .enter, "tab": .tab, "escape": .escape, "esc": .escape, "space": .space,
      "backspace": .delete, "delete": .delete, "forwarddelete": .forwardDelete, "up": .upArrow, "down": .downArrow,
      "left": .leftArrow, "right": .rightArrow, "home": .home, "end": .end, "pageup": .pageUp, "pagedown": .pageDown,
      "f1": .F1, "f2": .F2, "f3": .F3, "f4": .F4, "f5": .F5, "f6": .F6, "f7": .F7, "f8": .F8, "f9": .F9,
      "f10": .F10, "f11": .F11, "f12": .F12,
    ]
    if let key = keys[lower] { return key.rawValue }
    if name.count == 1 { return lower }
    throw AgentError("unknown key \(name)")
  }

  func modifierFlags(_ names: [String]) throws -> XCUIElement.KeyModifierFlags {
    var flags: XCUIElement.KeyModifierFlags = []
    for name in names {
      switch name.lowercased() {
      case "cmd", "command": flags.insert(.command)
      case "shift": flags.insert(.shift)
      case "option", "alt": flags.insert(.option)
      case "control", "ctrl": flags.insert(.control)
      default: throw AgentError("unknown modifier \(name)")
      }
    }
    return flags
  }
}
