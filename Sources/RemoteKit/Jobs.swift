import Foundation
import RemoteCore
import RemoteInspect

/// What a job needs from the viewer's session.
protocol JobSession: AnyObject, Sendable {
  /// The capture source the viewer sees now.
  var jobSource: (any CaptureSource)? { get }
  /// What the viewer may do now: it can change while a job runs.
  var jobGrant: Grant { get }
  /// Posts input as the viewer's own would go (the injector, or the demo pattern itself).
  func jobInject(_ event: InputEvent)
  func jobSend(_ message: ControlMessage)
  /// When the source last produced a frame (a change), and when the viewer's input last arrived, on `Clock`.
  var lastFrameAt: UInt64 { get }
  var lastInputAt: UInt64 { get }
  func noteInput(at time: UInt64)
  /// Keeps the source making frames while a job waits on them, though the viewer paused the video (balanced calls).
  func holdCapture(_ held: Bool)
}

/// Runs a viewer's jobs (Ideas/Remote Agents.md), one at a time: exact stills, frame sheets with sound, elements,
/// waits, input the host resolves, and the host tools when the host allows them.
final class JobRunner: @unchecked Sendable {
  private weak var session: (any JobSession)?
  private let host: RemoteHost
  private let lock = NSLock()
  private var marks: [String: UInt64] = [:]
  private var running = false

  init(session: any JobSession, host: RemoteHost) {
    self.session = session
    self.host = host
  }

  struct Failed: Error {
    var message: String
    init(_ message: String) { self.message = message }
  }

  func run(_ request: JobRequest) {
    let busy = lock.withLock { () -> Bool in
      if running { return true }
      running = true
      return false
    }
    if busy {
      session?.jobSend(.jobResult(JobResult(id: request.id, ok: false, text: "failed: another job is running")))
      return
    }
    Task {
      var lines: [String]
      var parts: [(String, Data)] = []
      var ok = true
      do {
        let job = try Job.parse(request.command)
        remoteLog("jobs", "running \(request.command)")
        (lines, parts) = try await perform(job)
      } catch let error as InspectError {
        ok = false
        lines = ["failed: \(error.message)"]
      } catch let error as Failed {
        ok = false
        lines = ["failed: \(error.message)"]
      } catch {
        ok = false
        lines = ["failed: \(error)"]
      }
      self.send(request.id, ok: ok, text: lines.joined(separator: "\n"), parts: parts)
      self.lock.withLock { self.running = false }
    }
  }

  /// The parts in pieces, then the result.
  private func send(_ id: UInt32, ok: Bool, text: String, parts: [(String, Data)]) {
    guard let session else { return }
    let chunk = 48 * 1024
    for (n, part) in parts.enumerated() {
      var offset = 0
      repeat {
        let end = min(offset + chunk, part.1.count)
        session.jobSend(
          .jobData(
            JobData(
              id: id, part: UInt8(n), offset: UInt32(offset), total: UInt32(part.1.count),
              bytes: part.1.subdata(in: offset..<end))))
        offset = end
      } while offset < part.1.count
    }
    session.jobSend(
      .jobResult(
        JobResult(id: id, ok: ok, text: text, parts: parts.map { JobResult.Part(name: $0.0, size: UInt32($0.1.count)) })))
  }

  // MARK: Jobs

  private func perform(_ job: Job) async throws -> ([String], [(String, Data)]) {
    guard let session, let source = session.jobSource else { throw Failed("not streaming") }
    // A window just picked has no size until its first grab (a polled source starts over on every pick).
    switch job {
    case .launch, .quit, .logs, .clipboard: break
    default:
      let deadline = Clock.now() + 2_000_000
      while source.geometry == nil, Clock.now() < deadline { try await Task.sleep(for: .milliseconds(10)) }
    }
    switch job {
    case .elements:
      guard let elements = source.elements() else { throw Failed("this host doesn't list elements for \(source.name)") }
      return (["ok elements \(elements.count) in \(source.name)"] + elementLines(elements), [])

    case .mark(let name):
      let now = Clock.now()
      lock.withLock { marks[name] = now }
      return (["ok mark \(name)"], [])

    case .input(let action):
      // A wait for the picture to settle usually follows: have the paused capture running by then.
      session.holdCapture(true)
      session.holdCapture(false)
      let (line, _) = try await post(action, session: session, source: source)
      return ([line], [])

    case .waitIdle(let quiet, let max):
      // Quiet: no change on screen and no input for that long. A source that fingerprints its picture is compared
      // poll to poll (watched for at least 100 ms), since its frames don't stop while the content stands still;
      // for the others every frame is a change.
      session.holdCapture(true)
      defer { session.holdCapture(false) }
      let start = Clock.now()
      var fingerprint = source.contentFingerprint()
      var changedAt = start - Swift.min(quiet.microseconds, start) + Swift.min(quiet.microseconds, 100_000)
      while true {
        let now = Clock.now()
        if fingerprint != nil {
          let latest = source.contentFingerprint()
          if latest != fingerprint { (fingerprint, changedAt) = (latest, now) }
        }
        let since = Swift.max(fingerprint != nil ? changedAt : session.lastFrameAt, session.lastInputAt)
        if now >= since + quiet.microseconds {
          return (["ok waitidle \(Int(quiet.ms)) ms quiet after \(Int(Double(now - start) / 1000)) ms"], [])
        }
        if now - start > max.microseconds { throw Failed("still changing after \(Int(max.ms)) ms") }
        try await Task.sleep(for: .milliseconds(fingerprint != nil ? 20 : 10))
      }

    case .waitFor(let reference, let gone, let max):
      let start = Clock.now()
      while true {
        let space = try self.space(source, elements: true)
        let found = (try? space.element(reference)) != nil
        if found != gone {
          let waited = Int(Double(Clock.now() - start) / 1000)
          return (["ok waitfor \(gone ? "gone " : "")\"\(reference)\" after \(waited) ms"], [])
        }
        if Clock.now() - start > max.microseconds {
          throw Failed("\"\(reference)\" \(gone ? "still there" : "not there") after \(Int(max.ms)) ms")
        }
        try await Task.sleep(for: .milliseconds(100))
      }

    case .waitWindow(let name, let max):
      guard let sources = host.windowSources else {
        throw Failed("this host shares one thing; share windows (-RemoteShare windows) to wait for one")
      }
      let start = Clock.now()
      let wanted = name.lowercased()
      while true {
        if let w = sources.list().first(where: {
          $0.app.lowercased() == wanted || $0.title.lowercased().hasPrefix(wanted) || $0.app.lowercased().hasPrefix(wanted)
        }) {
          return (["ok waitwindow \(w.id) \(w.width)x\(w.height) app=\"\(w.app)\" title=\"\(w.title)\""], [])
        }
        if Clock.now() - start > max.microseconds { throw Failed("no window of \"\(name)\" after \(Int(max.ms)) ms") }
        try await Task.sleep(for: .milliseconds(200))
      }

    case .shot(let options):
      return try await shot(options, session: session, source: source)

    case .capture(let options):
      return try await capture(options, session: session, source: source)

    case .resize(let w, let h):
      try Self.require(session.jobGrant.input, "this device may not control \(source.name)")
      guard let g = source.geometry else { throw Failed("no window size yet") }
      let width = w.points(extent: g.width, scale: g.pixelScale)
      let height = h.points(extent: g.height, scale: g.pixelScale)
      guard await source.resize(width: width, height: height) else {
        throw Failed("\(source.name) can't be resized from here (share a window in place)")
      }
      // Like input: a following waitidle waits for the new layout.
      session.noteInput(at: Clock.now())
      return (["ok resize \(fmt(width))x\(fmt(height)) pt"], [])

    case .launch, .quit, .logs, .clipboard:
      let grant = session.jobGrant
      try Self.require(grant.jobs && grant.input, "this device may not use host tools here")
      guard host.configuration.hostTools else {
        throw Failed("this host doesn't allow host tools (launch, quit, logs, clipboard); start it with them on")
      }
      return ([try await HostTools.run(job)], [])
    }
  }

  private static func require(_ allowed: Bool, _ reason: String) throws {
    if !allowed { throw Failed(reason) }
  }

  // MARK: Positions

  /// The shared content as a space to resolve positions in, its elements read when asked for.
  private func space(_ source: any CaptureSource, elements: Bool) throws -> Space {
    guard let g = source.geometry else { throw Failed("the content's size isn't known yet") }
    return Space(width: g.width, height: g.height, scale: g.pixelScale, elements: elements ? source.elements() : nil)
  }

  private static func needsElements(_ point: PointSpec?) -> Bool {
    if case .element = point { return true }
    return false
  }

  private static func needsElements(_ area: AreaSpec) -> Bool {
    if case .element = area { return true }
    return false
  }

  private static func needsElements(_ action: InputAction) -> Bool {
    switch action {
    case .click(_, _, let p, _), .move(let p, _): needsElements(p)
    case .drag(let a, let b, _): needsElements(a) || needsElements(b)
    case .scroll(_, _, let p): needsElements(p)
    case .key, .type: false
    }
  }

  // MARK: Input

  /// Posts `action` with the timing remote-cli uses; returns its line and when it took effect (a click's release,
  /// a key's press). A pointer command's modifier keys go down before it and up after it, as on a keyboard, so the
  /// host's injector posts the pointer's events with their flags.
  private func post(_ action: InputAction, session: any JobSession, source: any CaptureSource) async throws -> (
    String, UInt64
  ) {
    let held = action.heldModifiers
    guard !held.isEmpty else { return try await postAction(action, session: session, source: source) }
    try Self.require(session.jobGrant.input, "this device may not control \(source.name)")
    var flags: KeyModifiers = []
    for m in held {
      flags.insert(m.flag)
      session.jobInject(.key(usage: m.usage, down: true, modifiers: flags))
      try await Task.sleep(for: .milliseconds(10))
    }
    func release() async {
      for m in held.reversed() {
        try? await Task.sleep(for: .milliseconds(10))
        flags.remove(m.flag)
        session.jobInject(.key(usage: m.usage, down: false, modifiers: flags))
      }
    }
    do {
      let result = try await postAction(action, session: session, source: source)
      await release()
      return result
    } catch {
      await release()
      throw error
    }
  }

  private func postAction(_ action: InputAction, session: any JobSession, source: any CaptureSource) async throws -> (
    String, UInt64
  ) {
    try Self.require(session.jobGrant.input, "this device may not control \(source.name)")
    let held = action.heldModifiers.map { " " + $0.name }.joined()
    let space = try self.space(source, elements: Self.needsElements(action))
    func fraction(_ p: PointSpec) throws -> (Float, Float, String) {
      let r = try p.resolve(in: space)
      let text = "\(fmt(r.x)),\(fmt(r.y)) pt" + (r.note.map { " (\($0))" } ?? "")
      return (Float(r.x / space.width), Float(r.y / space.height), text)
    }
    func pause(_ ms: Int) async throws { try await Task.sleep(for: .milliseconds(ms)) }
    func inject(_ e: InputEvent) {
      session.jobInject(e)
      session.noteInput(at: Clock.now())
    }
    let size = "(content \(fmt(space.width))x\(fmt(space.height)) pt)"
    switch action {
    case .click(let button, let clicks, let point, _):
      let (x, y, text) = try fraction(point)
      inject(.pointerMove(x: x, y: y))
      try await pause(20)
      var effect = Clock.now()
      for n in 1...clicks {
        inject(.pointerButton(button, down: true, x: x, y: y, clicks: UInt8(n)))
        try await pause(30)
        effect = Clock.now()
        inject(.pointerButton(button, down: false, x: x, y: y, clicks: UInt8(n)))
        if n < clicks { try await pause(60) }
      }
      return ("ok \(action.verb)\(held) → \(text) \(size)", effect)
    case .move(let point, _):
      let (x, y, text) = try fraction(point)
      let t = Clock.now()
      inject(.pointerMove(x: x, y: y))
      return ("ok move\(held) → \(text) \(size)", t)
    case .drag(let a, let b, _):
      let (ax, ay, at) = try fraction(a)
      let (bx, by, bt) = try fraction(b)
      inject(.pointerMove(x: ax, y: ay))
      try await pause(20)
      let t = Clock.now()
      inject(.pointerButton(.left, down: true, x: ax, y: ay, clicks: 1))
      try await pause(50)
      for i in 1...10 {
        let f = Float(i) / 10
        inject(.pointerMove(x: ax + (bx - ax) * f, y: ay + (by - ay) * f))
        try await pause(20)
      }
      inject(.pointerButton(.left, down: false, x: bx, y: by, clicks: 1))
      return ("ok drag\(held) \(at) → \(bt) \(size)", t)
    case .scroll(let dy, let dx, let at):
      var where_ = ""
      if let at {
        let (x, y, text) = try fraction(at)
        inject(.pointerMove(x: x, y: y))
        where_ = " at \(text)"
        try await pause(20)
      }
      let t = Clock.now()
      inject(.scroll(dx: 0, dy: 0, continuous: true, phase: .began))
      for _ in 0..<8 {
        try await pause(16)
        inject(.scroll(dx: Float(dx / 8), dy: Float(dy / 8), continuous: true, phase: .changed))
      }
      try await pause(16)
      inject(.scroll(dx: 0, dy: 0, continuous: true, phase: .ended))
      return ("ok scroll \(fmt(dy)) \(fmt(dx))\(where_)", t)
    case .key(let chord):
      var flags: KeyModifiers = []
      for m in chord.modifiers {
        flags.insert(m.flag)
        inject(.key(usage: m.usage, down: true, modifiers: flags))
        try await pause(10)
      }
      let t = Clock.now()
      inject(.key(usage: chord.usage, down: true, modifiers: flags))
      try await pause(30)
      inject(.key(usage: chord.usage, down: false, modifiers: flags))
      for m in chord.modifiers.reversed() {
        try await pause(10)
        flags.remove(m.flag)
        inject(.key(usage: m.usage, down: false, modifiers: flags))
      }
      return ("ok key \(chord.description)", t)
    case .type(let text):
      let t = Clock.now()
      inject(.text(text))
      return ("ok type \"\(text)\"", t)
    }
  }

  // MARK: Stills

  private func shot(_ options: Job.Shot, session: any JobSession, source: any CaptureSource) async throws -> (
    [String], [(String, Data)]
  ) {
    guard let inspection = source.inspection() else {
      throw Failed("this host can't take exact pictures of \(source.name) yet")
    }
    // The moment asked for, on the host's clock.
    var target: UInt64?
    if let at = options.at {
      let base: UInt64
      if let mark = at.mark {
        guard let t = lock.withLock({ marks[mark] }) else { throw Failed("no mark \(mark)") }
        base = t
      } else {
        base = session.lastInputAt
        guard base > 0 else { throw Failed("no input yet to count from (use at mark:<name>+…)") }
      }
      target = UInt64(max(Int64(base) + at.offset, 0))
    }
    let collector = StillCollector(target: target)
    try await inspection.start(fps: 60, audio: false, onFrame: { collector.take($0) }, onAudio: { _ in })
    defer { Task { await inspection.stop() } }
    let started = Clock.now()
    // Until a frame at or after the moment (or the moment plus two frames with nothing new: the screen held still).
    while true {
      let now = Clock.now()
      if collector.done(now: now) { break }
      if now - started > 5_000_000 + UInt64(max(Int64(target ?? 0) - Int64(started), 0)) {
        guard collector.frame != nil else { throw Failed("no frame arrived from \(source.name)") }
        break
      }
      try await Task.sleep(for: .milliseconds(5))
    }
    await inspection.stop()
    guard let (frame, time) = collector.result else { throw Failed("no frame arrived from \(source.name)") }
    guard let g = source.geometry else { throw Failed("the content's size isn't known") }
    let scale = Double(frame.width) / max(g.width, 1)
    let space = Space(
      width: g.width, height: g.height, scale: scale,
      elements: Self.needsElements(options.area) || options.elements ? source.elements() : nil)
    guard let (rect, note) = try options.area.resolve(in: space) else { throw Failed("region auto is for captures") }
    var input = ShotReport.Input(
      frame: frame, scale: scale, area: rect.pixels(scale: scale).clamped(width: frame.width, height: frame.height),
      options: options, contentSize: (g.width, g.height))
    input.areaNote = note
    input.elements = space.elements
    if let target {
      input.frameTime = Int64(time) - Int64(target) + (options.at.map { $0.offset } ?? 0)
      if target < started {
        input.timeNote = "note: the moment had passed when the job arrived (\(Int(Double(started - target) / 1000)) ms ago); this frame is the screen then or later"
      }
    }
    let report = ShotReport.make(input)
    return (report.lines, report.parts)
  }

  // MARK: Captures

  private func capture(_ options: Job.Capture, session: any JobSession, source: any CaptureSource) async throws -> (
    [String], [(String, Data)]
  ) {
    guard let inspection = source.inspection() else {
      throw Failed("this host can't take exact pictures of \(source.name) yet")
    }
    let store = FrameStore()
    let audio = AudioCollector()
    let lastFrame = TimeBox()
    try await inspection.start(
      fps: options.fps, audio: options.audio,
      onFrame: { frame in
        store.add(frame)
        if !frame.quiet { lastFrame.set(frame.time) }
      }, onAudio: { audio.add($0) })
    let started = Clock.now()
    // The first frame is the picture before anything happens.
    while store.count == 0 {
      if Clock.now() - started > 5_000_000 {
        await inspection.stop()
        throw Failed("no frame arrived from \(source.name)")
      }
      try await Task.sleep(for: .milliseconds(5))
    }
    if options.audio { try await Task.sleep(for: .milliseconds(150)) }  // the sound stream starts a moment later
    var t0 = Clock.now()
    var triggerLine: String?
    if let trigger = options.trigger {
      do {
        let (line, effect) = try await post(trigger, session: session, source: source)
        t0 = effect
        triggerLine = line
      } catch {
        await inspection.stop()
        throw error
      }
    }
    // Until the duration has passed, or until nothing changed for 300 ms (at most the maximum).
    let quiet: UInt64 = 300_000
    while true {
      let now = Clock.now()
      if let duration = options.duration, now >= t0 + duration.microseconds { break }
      if options.duration == nil {
        if now >= t0 + options.maxDuration.microseconds { break }
        if now >= t0 + quiet, now - max(lastFrame.value, t0) >= quiet { break }
      }
      try await Task.sleep(for: .milliseconds(5))
    }
    let end = Clock.now()
    await inspection.stop()

    guard let g = source.geometry else { throw Failed("the content's size isn't known") }
    let scale = Double(store.width) / max(g.width, 1)
    let space = Space(
      width: g.width, height: g.height, scale: scale,
      elements: Self.needsElements(options.area) ? source.elements() : nil)
    var input = CaptureReport.Input(store: store, t0: t0, end: options.duration.map { t0 + $0.microseconds } ?? end, options: options, scale: scale)
    if let resolved = try options.area.resolve(in: space) {
      input.area = resolved.rect.pixels(scale: scale).clamped(width: store.width, height: store.height)
      input.areaNote = resolved.note
    }
    let area = options.area
    let elements = space.elements
    input.areaForSize = { size in
      let s = Space(width: Double(size.width) / scale, height: Double(size.height) / scale, scale: scale, elements: elements)
      return (try? area.resolve(in: s))?.map { $0.rect.pixels(scale: scale) }
    }
    input.trigger = triggerLine.map { $0.replacingOccurrences(of: "ok ", with: "") }.map { line in
      line.components(separatedBy: " (content").first ?? line
    }
    input.audio = AudioClip(chunks: audio.chunks, from: started, through: end)
    input.audioSource = inspection.audioSource
    input.outputLatency = inspection.outputLatency
    var report = CaptureReport.make(input)
    if let triggerLine { report.lines.insert(triggerLine.replacingOccurrences(of: "ok ", with: "trigger: "), at: 1) }
    return (report.lines, report.parts.map { ($0.name, $0.data) })
  }
}

/// The frame a still takes: the last one shown at the moment asked for.
final class StillCollector: @unchecked Sendable {
  let target: UInt64?
  private let lock = NSLock()
  private var best: (Bitmap, UInt64)?
  private var sawLater = false
  private var latest: UInt64 = 0

  init(target: UInt64?) { self.target = target }

  func take(_ frame: PixelFrame) {
    lock.withLock {
      latest = Clock.now()
      if let target, frame.time > target, best != nil {
        sawLater = true
        return
      }
      if !sawLater { best = (Bitmap(frame), frame.time) }
    }
  }

  var frame: Bitmap? { lock.withLock { best?.0 } }
  var result: (Bitmap, UInt64)? { lock.withLock { best } }

  /// Whether the frame is settled: a later one came, or the moment passed by two frames' time with none.
  func done(now: UInt64) -> Bool {
    lock.withLock {
      guard best != nil else { return false }
      guard let target else { return true }
      return sawLater || now > target + 40_000
    }
  }
}

final class AudioCollector: @unchecked Sendable {
  private let lock = NSLock()
  private var list: [AudioChunk] = []
  func add(_ chunk: AudioChunk) { lock.withLock { list.append(chunk) } }
  var chunks: [AudioChunk] { lock.withLock { list } }
}

final class TimeBox: @unchecked Sendable {
  private let lock = NSLock()
  private var time: UInt64 = 0
  func set(_ t: UInt64) { lock.withLock { time = t } }
  var value: UInt64 { lock.withLock { time } }
}

func fmt(_ v: Double) -> String { v == v.rounded() ? String(Int(v)) : String(format: "%.1f", v) }
