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
    /// Frames that lost datagrams and were rebuilt from parity.
    public var repairedFrames = 0
    /// The share of video datagrams lost over the last second, before repair.
    public var lossRate = 0.0
    public init() {}
  }

  public typealias DecoderFactory =
    @Sendable (@escaping @Sendable (VideoFrame) -> Void, @escaping @Sendable () -> Void) -> any VideoDecoder

  private let deviceName: String
  /// The link in use; replaced when the session moves to a better one (the USB cable).
  private var connection: any Connection
  private var linkID = 0
  private var candidates: [Int: any Connection] = [:]
  private var lastCounts = (expected: 0, received: 0, repaired: 0, lost: 0)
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

  public var onStateChange: (@Sendable (State) -> Void)?
  public var onFrame: (@Sendable (VideoFrame) -> Void)?
  public var onStats: (@Sendable (Stats) -> Void)?
  /// The host's wired addresses arrived: the app may look for a cable to it and call `move(to:)`.
  public var onLinks: (@Sendable (HostLinks) -> Void)?

  public init(
    deviceName: String, connection: any Connection, trust: any TrustStore, maxDimension: Int = 2560,
    maxFPS: Int = 60,
    makeDecoder: DecoderFactory = { VideoToolboxDecoder(onFrame: $0, onNeedsKeyframe: $1) }
  ) {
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

  public func close() {
    remoteLog("viewer", "closing")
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
      // Quietly: no goodbye, the host keeps the session and streams on the new link.
      for other in won.others + [won.old] { other.close() }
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
    switch event {
    case .ready(let identity):
      lock.withLock { host = identity }
      let codecs: [VideoCodec] = [.hevc, .h264]
      sendMessage(
        .hello(
          Hello(
            role: .viewer, deviceName: deviceName, codecs: codecs, maxDimension: UInt16(maxDimension),
            maxFPS: UInt8(maxFPS))))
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
      set(.waitingForStream)
    case .pairing(.denied):
      set(.closed(reason: "The host declined this device."))
    case .streamStarted(let info):
      assembler.reset()
      set(.streaming(info))
    case .pong(let sent):
      let rtt = Double(Clock.now() - sent) / 1000
      lock.withLock { stats.roundTrip = rtt }
    case .links(let links):
      onLinks?(links)
    case .bye(let reason):
      if !reason.isEmpty { set(.closed(reason: reason)) }
      lock.withLock { connection }.close()
    case .hello, .requestKeyframe, .input, .ping, .ackLTR, .lossReport:
      break
    }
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
        self.stats.lossRate = report.lossRate
        self.frames = 0
        self.bytes = 0
        self.statsStart = now
        return self.stats
      }
      remoteLog(
        "viewer",
        "\(snapshot.framesPerSecond) fps \(snapshot.bitsPerSecond / 1000) kbps rtt \(snapshot.roundTrip.map { String(format: "%.1f", $0) } ?? "-") ms loss \(String(format: "%.1f", snapshot.lossRate * 100))% repaired \(snapshot.repairedFrames) lost \(snapshot.lostFrames)")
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
