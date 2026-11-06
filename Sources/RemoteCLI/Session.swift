#if os(macOS)
import CoreImage
import Foundation
import ImageIO
import RemoteCore
import RemoteInspect
import RemoteKit
import UniformTypeIdentifiers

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
  /// The video starts paused, until a command needs live frames (screenshot, waitframe, pixel coordinates, zoom,
  /// settings, select): jobs take their own pictures on the host, which captures nothing for the video meanwhile,
  /// so a run of shots, clicks and waits costs neither side a 60 fps stream. `viewport` is what to show when it
  /// resumes.
  private var videoPaused = false
  private var viewport = NormalizedRect.full
  private var windows: [WindowInfo]?
  /// The mode the host puts this session's input in, when it lets viewers choose.
  private var inputMode: InputMode?
  private var shownPairing = false
  /// The session ended while the host was still deciding whether to let this device in.
  private var closedWhilePairing = false
  /// Jobs' parts as they arrive, and their results.
  private var jobParts: [UInt32: [UInt8: Data]] = [:]
  private var jobResults: [UInt32: JobResult] = [:]
  /// Where job parts are written without a `> path`, numbered in order.
  let outDirectory: URL
  private var jobCount = 0
  /// The first file of the latest shot or capture (`last`).
  private(set) var lastResult: URL?

  /// The next number for a file in `outDirectory`.
  func nextFileNumber() -> Int {
    condition.withLock {
      jobCount += 1
      return jobCount
    }
  }
  /// Where result lines go: stdout, or a collector while `serve` answers a tool call.
  var emit: @Sendable (String) -> Void = { say($0) }

  /// A person is at the terminal to compare a new host's code.
  let asks: Bool

  init(viewer: RemoteViewer, timeout: Double, outDirectory: URL, asks: Bool) {
    self.viewer = viewer
    self.timeout = timeout
    self.outDirectory = outDirectory
    self.asks = asks
    viewer.onJobData = { [weak self] data in
      guard let self else { return }
      self.condition.withLock {
        var part = self.jobParts[data.id, default: [:]][data.part] ?? Data(count: Int(data.total))
        if part.count != Int(data.total) { part = Data(count: Int(data.total)) }
        let end = Int(data.offset) + data.bytes.count
        if end <= part.count { part.replaceSubrange(Int(data.offset)..<end, with: data.bytes) }
        self.jobParts[data.id, default: [:]][data.part] = part
      }
    }
    viewer.onJobResult = { [weak self] result in
      guard let self else { return }
      self.condition.withLock {
        self.jobResults[result.id] = result
        self.condition.broadcast()
      }
    }
    viewer.onStateChange = { [weak self] in self?.changed($0) }
    viewer.onFrame = { [weak self] frame in
      guard let self else { return }
      self.condition.withLock {
        self.frame = frame
        self.frameCount += 1
        self.condition.broadcast()
      }
    }
    viewer.onInputMode = { [weak self] mode in
      guard let self else { return }
      self.condition.withLock {
        self.inputMode = mode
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
      if case .pairing(let code, _) = new, !shownPairing {
        shownPairing = true
        return code
      }
      return nil
    }
    if let showCode { say("pairing code \(Self.spaced(showCode)) — approve it on the host") }
    if case .pairing(_, hostVerified: false) = new { compareCode() }
  }

  /// A host this tool doesn't know: only a person can say the codes match. Without one the run stops here, before
  /// anything counts from a host nobody checked.
  private func compareCode() {
    guard asks else {
      condition.withLock {
        state = .closed(
          reason:
            "this host is new here and nobody can compare its code; pass --trust-new-host for a test host you started yourself")
        condition.broadcast()
      }
      return viewer.close()
    }
    say("this host is new here: does it show the same code? [y/N]")
    Thread.detachNewThread { [viewer] in
      if readLine()?.lowercased().hasPrefix("y") == true { viewer.confirmHost() } else { viewer.rejectHost() }
    }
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

  /// Streaming now (not closed, not still connecting).
  var isStreaming: Bool {
    condition.withLock {
      if case .streaming = state { return true }
      return false
    }
  }

  var streamInfo: StreamInfo? {
    condition.withLock {
      if case .streaming(let info) = state { return info }
      return nil
    }
  }

  // MARK: Connecting

  func connect() throws(Failure) {
    videoPaused = true
    viewer.startPaused()
    viewer.start()
    try wait(timeout, "the host to start the stream") {
      if case .streaming = state { return true }
      return false
    }
  }

  /// Resumes the paused video and waits for a frame of it (the host sends a keyframe on resuming).
  private func resumeVideo() throws(Failure) {
    guard videoPaused else { return }
    videoPaused = false
    let start = condition.withLock { frameCount }
    viewer.setViewport(viewport)
    try wait(timeout, "the stream to resume") { frameCount > start }
  }

  func close() {
    viewer.close()
  }

  // MARK: Running commands

  private func latestFrame() throws(Failure) -> VideoFrame {
    if condition.withLock({ frame == nil }) { try resumeVideo() }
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

  /// Runs `body` with the modifier keys held, as a keyboard sends them: each down in order, then up in reverse. The
  /// host keeps them and posts the pointer's events with their flags.
  private func holding(_ modifiers: [KeyChord.Modifier], _ body: () -> Void) {
    var flags: KeyModifiers = []
    for modifier in modifiers {
      flags.insert(modifier.flag)
      send(.key(usage: modifier.usage, down: true, modifiers: flags))
      Self.pause(10)
    }
    body()
    for modifier in modifiers.reversed() {
      Self.pause(10)
      flags.remove(modifier.flag)
      send(.key(usage: modifier.usage, down: false, modifiers: flags))
    }
  }

  private static func names(_ modifiers: [KeyChord.Modifier]) -> String {
    modifiers.map { " " + $0.name }.joined()
  }

  func run(_ command: Command) throws(Failure) {
    try requireStreaming()
    switch command {
    case .move, .click, .drag, .scroll, .key, .type, .input:
      if !viewer.grant.input { throw Failure("this host lets this device watch only, so it took no input") }
    default: break
    }
    switch command {
    case .wait(let s):
      // Wakes early only when the session ends.
      let deadline = Date(timeIntervalSinceNow: s)
      condition.lock()
      while closedFailure() == nil, condition.wait(until: deadline) {}
      let failure = closedFailure()
      condition.unlock()
      if let failure { throw failure }
      emit("ok wait \(fmt(s))")

    case .waitFrame:
      try resumeVideo()
      let start = condition.withLock { frameCount }
      try wait(timeout, "a new frame") { frameCount > start }
      let f = condition.withLock { frame! }
      emit("ok waitframe \(f.width)x\(f.height)")

    case .screenshot(let path):
      try resumeVideo()
      let f = try latestFrame()
      try Self.writePNG(f, to: path)
      emit("ok screenshot \(path) \(f.width)x\(f.height)")

    case .move(let x, let y, let modifiers):
      let p = try point(x, y)
      holding(modifiers) { send(.pointerMove(x: p.0, y: p.1)) }
      emit("ok move \(fmt(Double(p.0))) \(fmt(Double(p.1)))\(Self.names(modifiers))")

    case .click(let button, let clicks, let x, let y, let modifiers):
      let p = try point(x, y)
      holding(modifiers) {
        send(.pointerMove(x: p.0, y: p.1))
        Self.pause(20)
        for n in 1...clicks {
          send(.pointerButton(button, down: true, x: p.0, y: p.1, clicks: UInt8(n)))
          Self.pause(30)
          send(.pointerButton(button, down: false, x: p.0, y: p.1, clicks: UInt8(n)))
          if n < clicks { Self.pause(60) }
        }
      }
      let verb = clicks == 2 ? "doubleclick" : button == .right ? "rightclick" : "click"
      emit("ok \(verb) \(fmt(Double(p.0))) \(fmt(Double(p.1)))\(Self.names(modifiers))")

    case .drag(let x1, let y1, let x2, let y2, let modifiers):
      let a = try point(x1, y1)
      let b = try point(x2, y2)
      holding(modifiers) {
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
      }
      emit(
        "ok drag \(fmt(Double(a.0))) \(fmt(Double(a.1))) \(fmt(Double(b.0))) \(fmt(Double(b.1)))\(Self.names(modifiers))")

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
      emit("ok scroll \(fmt(dy)) \(fmt(dx))")

    case .key(let chord):
      // As a keyboard sends it: modifier keys down, the key with their flags, then everything up.
      var flags: KeyModifiers = []
      for modifier in chord.modifiers {
        flags.insert(modifier.flag)
        send(.key(usage: modifier.usage, down: true, modifiers: flags))
        Self.pause(10)
      }
      send(.key(usage: chord.usage, down: true, modifiers: flags))
      Self.pause(30)
      send(.key(usage: chord.usage, down: false, modifiers: flags))
      for modifier in chord.modifiers.reversed() {
        Self.pause(10)
        flags.remove(modifier.flag)
        send(.key(usage: modifier.usage, down: false, modifiers: flags))
      }
      emit("ok key \(chord.description)")

    case .type(let text):
      send(.text(text))
      emit("ok type \(quoted(text))")

    case .windows:
      condition.withLock { windows = nil }
      viewer.requestWindows()
      try wait(timeout, "the host's window list") { windows != nil }
      let list = condition.withLock { windows! }
      emit("ok windows \(list.count)")
      for w in list {
        emit("window \(w.id) \(w.width)x\(w.height) app=\(quoted(w.app)) title=\(quoted(w.title))")
      }

    case .selectName(let name):
      condition.withLock { windows = nil }
      viewer.requestWindows()
      try wait(timeout, "the host's window list") { windows != nil }
      let list = condition.withLock { windows! }
      let lower = name.lowercased()
      guard
        let match = list.first(where: { $0.app.lowercased() == lower })
          ?? list.first(where: { $0.title.lowercased().hasPrefix(lower) })
      else {
        throw Failure("no window of \(quoted(name)) (windows lists them; the host must let viewers pick windows)")
      }
      try run(.select(match.id))

    case .local(let command, let path):
      try run(command, to: path)

    case .select(let id):
      // The host shows a new window whole and streaming.
      (videoPaused, viewport) = (false, .full)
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
      emit("ok select \(id) \(info.width)x\(info.height) title=\(quoted(info.title))")

    case .input(let mode):
      condition.withLock { inputMode = nil }
      viewer.setInputMode(mode)
      let answered = (try? wait(min(timeout, 5), "the host's input mode") { inputMode != nil }) != nil
      try requireStreaming()
      guard answered, let used = condition.withLock({ inputMode }) else {
        throw Failure("the host doesn't switch input modes (only a Mac sharing windows does)")
      }
      guard used == mode else {
        throw Failure("the host kept background input: Remote on the host needs Accessibility to move its pointer")
      }
      emit("ok input \(mode == .localMouse ? "mouse" : "background")")

    case .info:
      let info = streamInfo!
      let (f, mode) = condition.withLock { (frame, inputMode) }
      let modeText = mode.map { " input=\($0 == .localMouse ? "mouse" : "background")" } ?? ""
      let frameText = f.map {
        " frame=\($0.width)x\($0.height) region=\(fmt($0.region.x)),\(fmt($0.region.y)),\(fmt($0.region.width)),\(fmt($0.region.height))"
      } ?? ""
      say(
        "ok info codec=\(info.codec) size=\(info.width)x\(info.height) fps=\(info.fps) bitrate=\(info.bitrate) source=\(info.sourceWidth)x\(info.sourceHeight) window=\(info.window) title=\(quoted(info.title))\(modeText)\(frameText)"
      )

    case .settings(let settings):
      try resumeVideo()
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
      emit("ok settings \(settings.maxDimension) \(settings.maxBitrate) \(settings.fps) \(codec)")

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

    case .job(let line, let job, let path):
      try runJob(line, job, to: path)
    }
  }

  /// Runs a job on the host, writes its parts and prints its lines, then `file <path>` for each part. A trailing
  /// `> path` names the first part's file (the others go beside it, named after it); without one they go to
  /// `outDirectory`, numbered. Returns the files written.
  @discardableResult
  func runJob(_ line: String, _ job: Job, to path: String? = nil) throws(Failure) -> [URL] {
    let id = viewer.runJob(line)
    try wait(job.expectedDuration + timeout, "the host to finish \(line.prefix { $0 != " " })") { jobResults[id] != nil }
    let (result, parts) = condition.withLock { () -> (JobResult, [UInt8: Data]) in
      defer {
        jobResults[id] = nil
        jobParts[id] = nil
      }
      jobCount += 1
      return (jobResults[id]!, jobParts[id] ?? [:])
    }
    let number = condition.withLock { jobCount }
    guard result.ok else { throw Failure(result.text) }
    for text in result.text.split(separator: "\n", omittingEmptySubsequences: false) { emit(String(text)) }
    var files: [URL] = []
    for (n, part) in result.parts.enumerated() {
      let data = parts[UInt8(n)] ?? Data()
      guard data.count == Int(part.size) else { throw Failure("\(part.name) arrived incomplete") }
      let url: URL
      if let path {
        let first = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        if n == 0 {
          url = first
        } else {
          let stem = first.deletingPathExtension().lastPathComponent
          url = first.deletingLastPathComponent().appendingPathComponent("\(stem)-\(part.name)")
        }
      } else {
        url = outDirectory.appendingPathComponent(String(format: "%03d-", number) + part.name)
      }
      do {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
      } catch {
        throw Failure("could not write \(url.path): \(error.localizedDescription)")
      }
      files.append(url)
      emit("file \(url.path)")
    }
    if case .shot = job, let first = files.first { lastResult = first }
    if case .capture = job, let first = files.first { lastResult = first }
    return files
  }

  /// Whether a decoded frame is a picture of the announced stream: its size, give or take a codec block.
  private static func showsStream(_ frame: VideoFrame, _ info: StreamInfo) -> Bool {
    abs(frame.width - Int(info.width)) < 16 && abs(frame.height - Int(info.height)) < 16
  }

  /// Sends the viewport and waits for a frame that shows it, so later pixel coordinates and screenshots match.
  private func zoom(to rect: NormalizedRect) throws(Failure) {
    (videoPaused, viewport) = (false, rect)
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
    emit(rect.isFull ? "ok zoom full" : "ok zoom \(text)")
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
#endif
