import Foundation
import RemoteCodec
import RemoteCore

/// The viewer's side of a session: pairs with the host, reassembles and decodes the stream, and sends input.
public final class RemoteViewer: @unchecked Sendable {
  public enum State: Sendable, Equatable {
    case connecting
    /// The host hasn't approved this device yet; show `code` next to the host's.
    case pairing(code: String)
    case waitingForStream
    case streaming(StreamInfo)
    case closed(reason: String?)
  }

  public struct Stats: Sendable, Equatable {
    public var framesPerSecond = 0
    public var bitsPerSecond = 0
    public var roundTrip: Double?
    public var lostFrames = 0
    /// Frames that lost datagrams and were rebuilt from parity, or completed by resent datagrams.
    public var repairedFrames = 0
    public var resentFrames = 0
    /// The share of video datagrams lost over the last second, before repair.
    public var lossRate = 0.0
    public init() {}
  }

  public typealias DecoderFactory =
    @Sendable (@escaping @Sendable (VideoFrame) -> Void, @escaping @Sendable () -> Void) -> any VideoDecoder

  /// VideoToolbox on Apple platforms; elsewhere the app passes its own.
  public static let platformDecoder: DecoderFactory = { onFrame, onNeedsKeyframe in
    #if canImport(VideoToolbox)
    VideoToolboxDecoder(onFrame: onFrame, onNeedsKeyframe: onNeedsKeyframe)
    #else
    DroppingDecoder()
    #endif
  }

  private let deviceName: String
  /// The link in use; replaced when the session moves to a better one (the USB cable).
  private var connection: any Connection
  private var linkID = 0
  private var candidates: [Int: any Connection] = [:]
  private var lastCounts = (expected: 0, received: 0, repaired: 0, lost: 0)
  private var lastHeard = Clock.now()
  private var resuming = false
  private var closing = false
  /// Arrival less capture time of this second's frames, and the lowest per second for the last ten (microseconds;
  /// the clocks differ by a constant).
  private var transitSamples: [Int64] = []
  /// Time spent reassembling and decoding, microseconds this second (REMOTE_DEBUG).
  private var receiveTime: UInt64 = 0
  private var transitMinima: [Int64] = []
  private let trust: any TrustStore
  private let assembler = FrameAssembler()
  private var decoder: (any VideoDecoder)!
  private let lock = NSLock()
  private var host: PeerIdentity?
  private var lastKeyframeRequest: UInt64 = 0
  private var pingTimer: DispatchSourceTimer?
  private var frames = 0
  private var bytes = 0
  private var statsStart = Clock.now()
  private var stats = Stats()
  private var state: State = .connecting
  public let maxDimension: Int
  public let maxFPS: Int
  /// What the decoder takes, offered to the host in order of preference.
  public let codecs: [VideoCodec]

  public var onStateChange: (@Sendable (State) -> Void)?
  public var onFrame: (@Sendable (VideoFrame) -> Void)?
  public var onStats: (@Sendable (Stats) -> Void)?
  /// A new link to the host the way the session first reached it, for when the current one fails (the cable
  /// unplugged): the session moves there and carries on.
  public var reconnect: (@Sendable () -> (any Connection)?)?
  /// The host's wired addresses arrived: the app may look for a cable to it and call `move(to:)`.
  public var onLinks: (@Sendable (HostLinks) -> Void)?
  /// The windows the host lets this viewer pick (empty: it shares one thing).
  public var onWindows: (@Sendable ([WindowInfo]) -> Void)?
  /// The mode the host puts this session's input in, from hosts that let viewers choose (a Mac sharing windows):
  /// when the stream starts and after `setInputMode`.
  public var onInputMode: (@Sendable (InputMode) -> Void)?
  /// A job's output files arriving in pieces, and its result (`runJob`).
  public var onJobData: (@Sendable (JobData) -> Void)?
  public var onJobResult: (@Sendable (JobResult) -> Void)?
  /// The host's agent token, for an approval without asking (`Hello.token`).
  public var token = ""

  /// This stream among the viewer's streams to the host, and what it asks for.
  public let streamID = UInt64.random(in: 1...UInt64.max)
  private var window: UInt32
  private var settings = StreamSettings.automatic
  private var viewport = NormalizedRect.full
  private var inputMode: InputMode?

  /// `window` asks for that window from a host that lets viewers choose (0: what it shares).
  public init(
    deviceName: String, connection: any Connection, trust: any TrustStore, maxDimension: Int = 2560,
    maxFPS: Int = 60, window: UInt32 = 0, codecs: [VideoCodec] = [.hevc, .h264],
    makeDecoder: DecoderFactory = RemoteViewer.platformDecoder
  ) {
    self.window = window
    self.codecs = codecs
    self.deviceName = deviceName
    self.connection = connection
    self.trust = trust
    self.maxDimension = maxDimension
    self.maxFPS = maxFPS
    decoder = makeDecoder(
      { [weak self] frame in self?.decoded(frame) },
      { [weak self] in
        self?.assembler.requireRecovery()
        self?.requestKeyframe()
      })
    assembler.onFrame = { [weak self] frame in
      guard let self else { return }
      let transit = Int64(bitPattern: Clock.now() &- frame.time)
      self.lock.withLock { self.transitSamples.append(transit) }
      if frame.isRecoveryPoint {
        remoteLog("viewer", "frame \(frame.index) \(frame.isKeyframe ? "keyframe" : "refresh") \(frame.data.count) bytes")
      }
      self.decoder.decode(frame)
      if frame.ltrToken != nil { self.sendMessage(.ackLTR(frame.index)) }
    }
    assembler.onLoss = { [weak self] in self?.requestKeyframe() }
    assembler.onNack = { [weak self] entries in self?.sendMessage(.nack(entries)) }
  }

  public func start() {
    let (connection, id) = lock.withLock { () -> (any Connection, Int) in
      linkID = Self.nextLinkID()
      return (self.connection, linkID)
    }
    connection.start { [weak self] event in self?.handle(event, link: id) }
  }

  private static let linkIDs = NSLock()
  nonisolated(unsafe) private static var lastLinkID = 0
  private static func nextLinkID() -> Int { linkIDs.withLock { lastLinkID += 1; return lastLinkID } }

  public func send(_ event: InputEvent) {
    guard case .streaming = lock.withLock({ state }) else { return }
    sendMessage(.input(event))
  }

  private func sendMessage(_ message: ControlMessage) {
    lock.withLock { connection }.sendMessage(message.encoded())
  }

  /// The link the session uses now.
  public var currentLink: any Connection { lock.withLock { connection } }

  /// Resolution, bitrate cap, frame rate and codec for this stream (0 or nil: automatic).
  public func setSettings(_ new: StreamSettings) {
    lock.withLock { settings = new }
    sendMessage(.streamSettings(new))
  }

  /// The part of the source on screen: the host sends only that, at full detail. `.none` pauses the stream (it's
  /// hidden behind another one).
  /// Before `start`: the video starts paused (`Hello.paused`), until `setViewport` shows some of it.
  public func startPaused() { lock.withLock { viewport = .none } }

  public func setViewport(_ rect: NormalizedRect) {
    let changed = lock.withLock { () -> Bool in
      defer { viewport = rect }
      return viewport != rect
    }
    if changed { sendMessage(.viewport(rect)) }
  }

  /// Asks the host to put this session's input in the background or on its own pointer (`InputMode`); the mode it
  /// uses comes to `onInputMode`.
  public func setInputMode(_ mode: InputMode) {
    lock.withLock { inputMode = mode }
    sendMessage(.inputMode(mode))
  }

  /// Asks which windows the host lets this viewer pick; the answer comes to `onWindows`.
  public func requestWindows() {
    remoteLog("viewer", "asking for the host's windows")
    sendMessage(.listWindows)
  }

  /// Shows another of the host's windows in this stream.
  public func selectWindow(_ id: UInt32) {
    lock.withLock {
      window = id
      viewport = .full
    }
    sendMessage(.selectWindow(id))
  }

  public func close() {
    remoteLog("viewer", "closing")
    lock.withLock { closing = true }
    let (connection, others) = lock.withLock { () -> (any Connection, [any Connection]) in
      defer { candidates = [:] }
      return (self.connection, Array(candidates.values))
    }
    connection.sendMessage(ControlMessage.bye(reason: "").encoded())
    connection.close()
    for c in others { c.close() }
  }

  /// Tries other links to the same host (the USB cable): the first that connects to the same host certificate takes
  /// over the session, and the host moves its stream there without restarting it.
  public func move(to links: [any Connection]) {
    var ids: [Int] = []
    for link in links {
      let id = Self.nextLinkID()
      ids.append(id)
      lock.withLock { candidates[id] = link }
      link.start { [weak self] event in self?.handleCandidate(event, link: id) }
    }
    // A link that leads nowhere waits rather than fails: give up on it after a while.
    DispatchQueue.global().asyncAfter(deadline: .now() + 10) { [weak self, ids] in
      guard let self else { return }
      let stale = self.lock.withLock { ids.compactMap { self.candidates.removeValue(forKey: $0) } }
      for link in stale { link.close() }
    }
  }

  private func handleCandidate(_ event: ConnectionEvent, link id: Int) {
    let isCurrent = lock.withLock { linkID == id }
    if isCurrent { return handle(event, link: id) }
    switch event {
    case .ready(let identity):
      let won = lock.withLock { () -> (old: any Connection, others: [any Connection])? in
        guard let candidate = candidates.removeValue(forKey: id), identity.fingerprint == host?.fingerprint else {
          return nil
        }
        let others = Array(candidates.values)
        candidates = [:]
        let old = connection
        connection = candidate
        linkID = id
        return (old, others)
      }
      guard let won else {
        lock.withLock { candidates.removeValue(forKey: id) }?.close()
        return
      }
      remoteLog("viewer", "moved to another link")
      lock.withLock {
        resuming = false
        lastHeard = Clock.now()
      }
      // Quietly: no goodbye, the host keeps the session and streams on the new link. The old link closes a little
      // later: the host moves the stream when this link's hello arrives, and closing first would end the session.
      for other in won.others { other.close() }
      let old = won.old
      DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { old.close() }
      // In case the host gave up on the old link and starts over (it ignores this otherwise).
      sendHello()
      // The host closes the old link once it has moved; the first frames on the new one start from a keyframe.
      assembler.reset()
    case .closed:
      lock.withLock { _ = candidates.removeValue(forKey: id) }
    case .message, .datagram:
      break
    }
  }

  private func handle(_ event: ConnectionEvent, link: Int) {
    guard link == lock.withLock({ linkID }) else { return }  // the link the session left
    if case .closed = event {} else { lock.withLock { lastHeard = Clock.now() } }
    switch event {
    case .ready(let identity):
      lock.withLock { host = identity }
      sendHello()
      startPings()
    case .message(let data):
      guard let message = try? ControlMessage(decoding: data) else { return }
      handle(message)
    case .datagram(let data):
      let start = remoteDebug ? Clock.now() : 0
      assembler.receive(data)
      let spent = remoteDebug ? Clock.now() - start : 0
      lock.withLock {
        bytes += data.count
        receiveTime += spent
      }
    case .closed(let reason):
      if reason != nil, resume(because: reason!) { return }
      if lock.withLock({ resuming }) { return }
      pingTimer?.cancel()
      decoder.invalidate()
      set(.closed(reason: reason))
    }
  }

  private func handle(_ message: ControlMessage) {
    switch message {
    case .pairing(.pending(let code)):
      set(.pairing(code: code))
    case .pairing(.approved):
      if let host = lock.withLock({ host }) { trust.trust(host.fingerprint, name: host.name) }
      // A new session on the host (also one that started over after a reconnect) gets this stream's wishes again.
      let (settings, viewport, inputMode) = lock.withLock { (settings, viewport, inputMode) }
      if settings != .automatic { sendMessage(.streamSettings(settings)) }
      if !viewport.isFull { sendMessage(.viewport(viewport)) }
      if let inputMode { sendMessage(.inputMode(inputMode)) }
      set(.waitingForStream)
    case .pairing(.denied):
      set(.closed(reason: "The host declined this device."))
    case .streamStarted(let info):
      // A new size, codec, frame rate or window carries on: the host's frame numbers continue across its encoders,
      // and the new picture's keyframe (which may already be here) brings its parameter sets.
      if info.window != 0 { lock.withLock { window = info.window } }
      set(.streaming(info))
    case .windows(let list):
      remoteLog("viewer", "the host's windows: \(list.map { "\($0.id) \($0.app)" })")
      onWindows?(list)
    case .pong(let sent):
      let rtt = Double(Clock.now() - sent) / 1000
      lock.withLock { stats.roundTrip = rtt }
    case .links(let links):
      onLinks?(links)
    case .bye(let reason):
      if !reason.isEmpty { set(.closed(reason: reason)) }
      lock.withLock { connection }.close()
    case .jobData(let part):
      onJobData?(part)
    case .jobResult(let result):
      onJobResult?(result)
    case .inputMode(let mode):
      remoteLog("viewer", "input mode \(mode)")
      onInputMode?(mode)
    case .hello, .requestKeyframe, .input, .ping, .ackLTR, .lossReport, .nack, .streamSettings, .viewport, .listWindows,
      .selectWindow, .job:
      break
    }
  }

  private func sendHello() {
    sendMessage(
      .hello(
        Hello(
          role: .viewer, deviceName: deviceName, codecs: codecs, maxDimension: UInt16(maxDimension),
          maxFPS: UInt8(maxFPS), streamID: streamID, window: lock.withLock { window }, token: token,
          paused: lock.withLock { viewport.isEmpty })))
  }

  /// Asks the host to run a job (one command line of RemoteInspect's job language); the answer comes to
  /// `onJobData` and `onJobResult` with the same id.
  public func runJob(_ command: String) -> UInt32 {
    let id = lock.withLock { () -> UInt32 in
      jobCounter &+= 1
      return jobCounter
    }
    sendMessage(.job(JobRequest(id: id, command: command)))
    return id
  }
  private var jobCounter: UInt32 = 0

  /// The link failed or went quiet: reach the host again the way the session started, and give up after 10 s.
  private func resume(because reason: String) -> Bool {
    let start = lock.withLock { () -> Bool in
      guard !closing, !resuming, host != nil, reconnect != nil else { return false }
      switch state {
      case .streaming, .waitingForStream: break
      default: return false
      }
      resuming = true
      return true
    }
    guard start, let link = reconnect?() else { return false }
    remoteLog("viewer", "link lost (\(reason)); reconnecting")
    move(to: [link])
    DispatchQueue.global().asyncAfter(deadline: .now() + 10) { [weak self] in
      guard let self, self.lock.withLock({ self.resuming }) else { return }
      self.lock.withLock { self.resuming = false }
      self.pingTimer?.cancel()
      self.decoder.invalidate()
      self.set(.closed(reason: "Lost the connection to the host."))
    }
    return true
  }

  private func decoded(_ frame: VideoFrame) {
    lock.withLock { frames += 1 }
    onFrame?(frame)
  }

  private func requestKeyframe() {
    let now = Clock.now()
    let send = lock.withLock { () -> Bool in
      guard now - lastKeyframeRequest > 250_000 else { return false }
      lastKeyframeRequest = now
      return true
    }
    if send { sendMessage(.requestKeyframe) }
  }

  private func startPings() {
    let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "dev.v57.remote.viewer.ping"))
    timer.schedule(deadline: .now() + 1, repeating: 1)
    timer.setEventHandler { [weak self] in
      guard let self else { return }
      // Pongs come back every second: silence for 2.5 s means the link is gone even if it hasn't failed (an
      // unplugged cable leaves it waiting).
      if self.lock.withLock({ Clock.now() - self.lastHeard > 2_500_000 }) {
        // The silent link closes once the new one has had time to reach the host, which moves the stream then.
        let old = self.currentLink
        if self.resume(because: "no answer for 2.5 s") {
          DispatchQueue.global().asyncAfter(deadline: .now() + 3) { old.close() }
        }
      }
      self.sendMessage(.ping(Clock.now()))
      let now = Clock.now()
      let counts = (
        expected: self.assembler.expectedShards, received: self.assembler.receivedShards,
        repaired: self.assembler.repairedFrames, lost: self.assembler.lostFrames
      )
      let report = self.lock.withLock { () -> LossReport in
        defer { self.lastCounts = counts }
        var queueDelay = 0
        if !self.transitSamples.isEmpty {
          let sorted = self.transitSamples.sorted()
          self.transitMinima.append(sorted[0])
          if self.transitMinima.count > 10 { self.transitMinima.removeFirst() }
          let median = sorted[sorted.count / 2]
          queueDelay = Int(max(0, median - self.transitMinima.min()!) / 1000)
          self.transitSamples.removeAll(keepingCapacity: true)
        }
        return LossReport(
          expectedShards: UInt32(clamping: counts.expected - self.lastCounts.expected),
          receivedShards: UInt32(clamping: counts.received - self.lastCounts.received),
          repairedFrames: UInt16(clamping: counts.repaired - self.lastCounts.repaired),
          lostFrames: UInt16(clamping: counts.lost - self.lastCounts.lost),
          roundTripMs: UInt16(clamping: Int((self.stats.roundTrip ?? 0).rounded())),
          queueDelayMs: UInt16(clamping: queueDelay))
      }
      if report.expectedShards > 0 { self.sendMessage(.lossReport(report)) }
      let snapshot = self.lock.withLock { () -> Stats in
        let seconds = max(Double(now - self.statsStart) / 1_000_000, 0.001)
        self.stats.framesPerSecond = Int((Double(self.frames) / seconds).rounded())
        self.stats.bitsPerSecond = Int(Double(self.bytes * 8) / seconds)
        if remoteDebug { remoteLog("viewer", "receive path busy \(self.receiveTime / 1000) ms of the last second") }
        self.receiveTime = 0
        self.stats.lostFrames = counts.lost
        self.stats.repairedFrames = counts.repaired
        self.stats.resentFrames = self.assembler.resentFrames
        self.stats.lossRate = report.lossRate
        self.frames = 0
        self.bytes = 0
        self.statsStart = now
        return self.stats
      }
      remoteLog(
        "viewer",
        "\(snapshot.framesPerSecond) fps \(snapshot.bitsPerSecond / 1000) kbps rtt \(snapshot.roundTrip.map { String(format: "%.1f", $0) } ?? "-") ms loss \(String(format: "%.1f", snapshot.lossRate * 100))% repaired \(snapshot.repairedFrames) resent \(snapshot.resentFrames) lost \(snapshot.lostFrames)")
      self.onStats?(snapshot)
    }
    pingTimer = timer
    timer.resume()
  }

  private func set(_ new: State) {
    let changed = lock.withLock { () -> Bool in
      guard state != new else { return false }
      state = new
      return true
    }
    if changed {
      remoteLog("viewer", "\(new)")
      onStateChange?(new)
    }
  }
}

/// Decodes nothing: the stand-in where a platform has no decoder yet.
final class DroppingDecoder: VideoDecoder, @unchecked Sendable {
  func decode(_ frame: EncodedFrame) {}
  func invalidate() {}
}
