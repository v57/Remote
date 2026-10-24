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
    public init() {}
  }

  public typealias DecoderFactory =
    @Sendable (@escaping @Sendable (VideoFrame) -> Void, @escaping @Sendable () -> Void) -> any VideoDecoder

  private let deviceName: String
  private let connection: any Connection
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
      { [weak self] in self?.requestKeyframe() })
    assembler.onFrame = { [weak self] frame in self?.decoder.decode(frame) }
    assembler.onLoss = { [weak self] in self?.requestKeyframe() }
  }

  public func start() {
    connection.start { [weak self] event in self?.handle(event) }
  }

  public func send(_ event: InputEvent) {
    guard case .streaming = lock.withLock({ state }) else { return }
    connection.sendMessage(ControlMessage.input(event).encoded())
  }

  public func close() {
    remoteLog("viewer", "closing")
    connection.sendMessage(ControlMessage.bye(reason: "").encoded())
    connection.close()
  }

  private func handle(_ event: ConnectionEvent) {
    switch event {
    case .ready(let identity):
      lock.withLock { host = identity }
      let codecs: [VideoCodec] = [.hevc, .h264]
      connection.sendMessage(
        ControlMessage.hello(
          Hello(
            role: .viewer, deviceName: deviceName, codecs: codecs, maxDimension: UInt16(maxDimension),
            maxFPS: UInt8(maxFPS))
        ).encoded())
      startPings()
    case .message(let data):
      guard let message = try? ControlMessage(decoding: data) else { return }
      handle(message)
    case .datagram(let data):
      lock.withLock { bytes += data.count }
      assembler.receive(data)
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
    case .bye(let reason):
      if !reason.isEmpty { set(.closed(reason: reason)) }
      connection.close()
    case .hello, .requestKeyframe, .input, .ping:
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
    if send { connection.sendMessage(ControlMessage.requestKeyframe.encoded()) }
  }

  private func startPings() {
    let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "dev.v57.remote.viewer.ping"))
    timer.schedule(deadline: .now() + 1, repeating: 1)
    timer.setEventHandler { [weak self] in
      guard let self else { return }
      self.connection.sendMessage(ControlMessage.ping(Clock.now()).encoded())
      let now = Clock.now()
      let snapshot = self.lock.withLock { () -> Stats in
        let seconds = max(Double(now - self.statsStart) / 1_000_000, 0.001)
        self.stats.framesPerSecond = Int((Double(self.frames) / seconds).rounded())
        self.stats.bitsPerSecond = Int(Double(self.bytes * 8) / seconds)
        self.stats.lostFrames = self.assembler.lostFrames
        self.frames = 0
        self.bytes = 0
        self.statsStart = now
        return self.stats
      }
      remoteLog(
        "viewer",
        "\(snapshot.framesPerSecond) fps \(snapshot.bitsPerSecond / 1000) kbps rtt \(snapshot.roundTrip.map { String(format: "%.1f", $0) } ?? "-") ms lost \(snapshot.lostFrames)")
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
