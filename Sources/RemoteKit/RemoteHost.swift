import Foundation
import RemoteCodec
import RemoteCore
import RemoteInput

/// Serves one viewer at a time: approves it (or asks the user), then streams the capture source and injects its
/// input. Every layer comes in from outside, so tests and experiments can swap any of them.
public final class RemoteHost: @unchecked Sendable {
  public struct Configuration: Sendable {
    public var deviceName: String
    public var codecs: [VideoCodec]
    public var bitrate: Int
    public var fps: Int
    public var maxDimension: Int
    /// Send a smaller picture when the link's bitrate can't carry a sharp full-size one, for the viewer to upscale.
    public var scalesResolution: Bool
    /// This host's certificate fingerprint, for the pairing code.
    public var fingerprint: String

    public init(
      deviceName: String, fingerprint: String, codecs: [VideoCodec] = [.hevc, .h264], bitrate: Int = 20_000_000,
      fps: Int = 60, maxDimension: Int = 2560, scalesResolution: Bool = true
    ) {
      self.deviceName = deviceName
      self.fingerprint = fingerprint
      self.codecs = codecs
      self.bitrate = bitrate
      self.fps = fps
      self.maxDimension = maxDimension
      self.scalesResolution = scalesResolution
    }
  }

  /// The resolution steps, as fractions of the captured size (2560×1600 → 1600×1000 → 1280×800).
  static let resolutionSteps = [1, 0.625, 0.5]
  /// Bits per pixel per frame below which a step looks blurry and the next smaller one looks better upscaled.
  static let bitsPerPixel = 0.04
  /// Steps smaller than this on their longest side aren't used: below it, upscaling can't bring text back.
  static let smallestStep = 1280

  /// `width`×`height` at `scale`, even on both sides (encoders want even sizes).
  static func size(width: Int, height: Int, scale: Double) -> (width: Int, height: Int) {
    guard scale < 1 else { return (width, height) }
    return (Int((Double(width) * scale / 2).rounded()) * 2, Int((Double(height) * scale / 2).rounded()) * 2)
  }

  /// The largest step `bitrate` carries at `fps` frames per second, or the smallest step there is.
  static func step(for bitrate: Int, width: Int, height: Int, fps: Int) -> Double {
    let usable = resolutionSteps.filter { $0 == 1 || Double(max(width, height)) * $0 >= Double(smallestStep) }
    return usable.first { scale in
      let (w, h) = size(width: width, height: height, scale: scale)
      return Double(w * h * max(fps, 1)) * bitsPerPixel <= Double(bitrate)
    } ?? usable.last ?? 1
  }

  public struct PairingRequest: Sendable, Identifiable {
    public var id: String { fingerprint }
    public let deviceName: String
    public let fingerprint: String
    public let code: String
    let decide: @Sendable (Bool) -> Void
    public func approve() { decide(true) }
    public func deny() { decide(false) }
  }

  public enum State: Sendable, Equatable {
    case idle
    case pairing(viewer: String, code: String)
    case streaming(viewer: String, StreamInfo)
  }

  public typealias EncoderFactory =
    @Sendable (EncoderSettings, @escaping @Sendable (EncodedFrame) -> Void) throws -> any VideoEncoder

  public let configuration: Configuration
  private let makeSource: @Sendable () -> any CaptureSource
  private let injector: any InputInjector
  private let trust: any TrustStore
  private let makeEncoder: EncoderFactory
  private let lock = NSLock()
  private var session: Session?
  /// Connections whose peer isn't known yet.
  private var connecting: [Session] = []

  public var onPairingRequest: (@Sendable (PairingRequest) -> Void)?
  public var onStateChange: (@Sendable (State) -> Void)?

  public init(
    configuration: Configuration, trust: any TrustStore, injector: any InputInjector,
    makeSource: @escaping @Sendable () -> any CaptureSource,
    makeEncoder: @escaping EncoderFactory = { try VideoToolboxEncoder(settings: $0, onEncoded: $1) }
  ) {
    self.configuration = configuration
    self.trust = trust
    self.injector = injector
    self.makeSource = makeSource
    self.makeEncoder = makeEncoder
  }

  /// The host's wired link-local addresses and port, sent to the viewer so it can move to a cable (set by the app,
  /// which knows the network side).
  public var links: (@Sendable () -> HostLinks?)?

  /// Takes a new connection. Once its peer is known: a second viewer is turned away while one is connected, and the
  /// connected viewer arriving again over another link (the USB cable) moves the session there.
  public func accept(_ connection: any Connection) {
    let session = Session(host: self, connection: connection)
    lock.withLock { connecting.append(session) }
    session.start()
  }

  public func disconnect() {
    lock.withLock { session }?.close()
  }

  fileprivate enum Placement {
    case primary
    case moved(into: Session)
    case busy
  }

  /// Decides what a new connection's session is, once its peer is known.
  fileprivate func place(_ candidate: Session, peer: PeerIdentity) -> Placement {
    lock.withLock {
      connecting.removeAll { $0 === candidate }
      guard let current = session else {
        session = candidate
        return .primary
      }
      if current !== candidate, current.peerFingerprint == peer.fingerprint, current.isApproved { return .moved(into: current) }
      return .busy
    }
  }

  fileprivate func ended(_ session: Session) {
    let wasCurrent = lock.withLock { () -> Bool in
      connecting.removeAll { $0 === session }
      guard self.session === session else { return false }
      self.session = nil
      return true
    }
    if wasCurrent { onStateChange?(.idle) }
  }

  // MARK: - One viewer

  fileprivate final class Session: @unchecked Sendable {
    // Strong on purpose: the host drops the session when it ends, which breaks the cycle.
    let host: RemoteHost
    /// The link in use; replaced when the viewer moves to another one.
    private(set) var connection: any Connection
    private var connectionID = 0
    let lock = NSLock()
    var peer: PeerIdentity?
    var hello: Hello?
    var approved = false
    var source: (any CaptureSource)?
    var encoder: (any VideoEncoder)?
    var request: EncodeRequest = .normal
    var lastRecovery: UInt64 = 0
    var streamInfo: StreamInfo?
    var closed = false
    /// The share of parity shards per block, and the encoder's bitrate, tuned from the viewer's loss reports.
    var parity = 0.15
    var bitrate = 0
    var calmSeconds = 0
    var queuedSeconds = 0
    /// Long-term reference tokens by frame index since the latest keyframe: a keyframe clears the decoder's
    /// references, so acknowledgements of earlier frames must not reach the encoder.
    var ltrTokens: [UInt32: UInt32] = [:]
    /// The last 90 frames' datagrams by block, for resends.
    var sent: [UInt32: [(dataCount: Int, packets: [Data])]] = [:]
    var sentOrder: [UInt32] = []
    var resentPackets = 0
    var lastDecrease: UInt64 = 0
    /// The resolution step in use (`resolutionSteps`), the captured size it applies to, and the seconds the bitrate
    /// has had room for the next larger step.
    var scale = 1.0
    var captureSize: (width: Int, height: Int)?
    var roomySeconds = 0
    /// Frames captured this second, and the last five seconds' counts: a still window sends a frame now and then and
    /// each can take many bits, so the step follows the frame rate the content actually has.
    var capturedFrames = 0
    var recentFrameRates: [Int] = []
    let scaler = FrameScaler()
    lazy var pacer = DatagramPacer { [weak self] packet in self?.lock.withLock({ self?.connection })?.sendDatagram(packet) }
    /// Another session's link this one now only forwards from (the viewer moved there).
    weak var movedInto: Session?

    private static let linkIDs = NSLock()
    nonisolated(unsafe) private static var lastLinkID = 0
    static func nextLinkID() -> Int { linkIDs.withLock { lastLinkID += 1; return lastLinkID } }

    var peerFingerprint: String? { lock.withLock { peer?.fingerprint } }
    var isApproved: Bool { lock.withLock { approved } }

    init(host: RemoteHost, connection: any Connection) {
      self.host = host
      self.connection = connection
    }

    func start() {
      let id = lock.withLock { () -> Int in
        connectionID = Session.nextLinkID()
        return connectionID
      }
      connection.start { [weak self] event in self?.handle(event, link: id) }
    }

    func handle(_ event: ConnectionEvent, link: Int) {
      if let target = movedInto { return target.handle(event, link: link) }
      guard link == lock.withLock({ connectionID }) else { return }  // the link the viewer left
      switch event {
      case .ready(let identity):
        lock.withLock { peer = identity }
        switch host.place(self, peer: identity) {
        case .primary: break
        case .moved(let current):
          movedInto = current
          current.move(to: connection, link: link, forwarder: self)
        case .busy:
          send(.bye(reason: "\(host.configuration.deviceName) is already shared with another device."))
          DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { [connection] in connection.close() }
        }
      case .message(let data):
        guard let message = try? ControlMessage(decoding: data) else { return }
        handle(message)
      case .datagram:
        break
      case .closed(let reason):
        // A link that failed (the cable unplugged, Wi-Fi gone) isn't the viewer leaving: keep capturing for a while
        // in case it comes back over another link.
        guard reason != nil, isApproved else { return teardown() }
        let orphan = lock.withLock { () -> Int in
          orphaned += 1
          return orphaned
        }
        remoteLog("host", "the viewer's link failed (\(reason!)); waiting for it to come back")
        DispatchQueue.global().asyncAfter(deadline: .now() + 6) { [weak self] in
          guard let self, self.lock.withLock({ self.orphaned == orphan && !self.resumed(since: orphan) }) else { return }
          remoteLog("host", "the viewer didn't come back")
          self.teardown()
        }
      }
    }

    /// Bumped when a link fails and when the viewer comes back, so a pending give-up knows it's stale.
    var orphaned = 0
    var resumedAt = 0
    func resumed(since orphan: Int) -> Bool { resumedAt >= orphan }

    /// The viewer reached this host again over `newConnection` (a better link): stream there from now on.
    /// The session the new link's events arrive at, kept alive here: the connection holds it weakly.
    var forwarder: Session?

    func move(to newConnection: any Connection, link: Int, forwarder: Session) {
      let old = lock.withLock { () -> any Connection in
        let old = connection
        connection = newConnection
        connectionID = link
        self.forwarder = forwarder
        resumedAt = orphaned
        return old
      }
      remoteLog("host", "the viewer moved to another link")
      // The viewer closes the old link once it has switched; the host's side may be ready first, so it only
      // closes it later, in case the viewer never does.
      DispatchQueue.global().asyncAfter(deadline: .now() + 2) { old.close() }
      requestRecovery(.keyframe)
    }

    func handle(_ message: ControlMessage) {
      switch message {
      case .hello(let viewerHello):
        // A viewer that moved links says hello again in case this host had given up on it; this session hadn't.
        if isApproved { return }
        guard viewerHello.role == .viewer, let peer = lock.withLock({ peer }) else { return close() }
        lock.withLock { hello = viewerHello }
        if host.trust.isTrusted(peer.fingerprint) {
          approve(remember: false)
        } else {
          let code = PairingCode.make(host.configuration.fingerprint, peer.fingerprint)
          send(.pairing(.pending(code: code)))
          host.onStateChange?(.pairing(viewer: viewerHello.deviceName, code: code))
          let request = PairingRequest(deviceName: viewerHello.deviceName, fingerprint: peer.fingerprint, code: code) {
            [weak self] allowed in
            guard let self else { return }
            if allowed { self.approve(remember: true) } else { self.send(.pairing(.denied)); self.close() }
          }
          host.onPairingRequest?(request)
        }
      case .requestKeyframe:
        remoteLog("host", "the viewer asks for a recovery point")
        requestRecovery(.recovery)
      case .ackLTR(let index):
        let (encoder, token) = lock.withLock { (encoder, ltrTokens[index]) }
        if let token { encoder?.acknowledge(ltrToken: token) }
      case .lossReport(let report):
        adapt(to: report)
      case .nack(let entries):
        resend(entries)
      case .input(let event):
        guard lock.withLock({ approved }), let geometry = lock.withLock({ source })?.geometry else { return }
        host.injector.inject(event, into: geometry)
      case .ping(let t):
        send(.pong(t))
      case .bye:
        close()
      case .pairing, .streamStarted, .pong, .links:
        break
      }
    }

    func approve(remember: Bool) {
      guard let peer = lock.withLock({ peer }), let hello = lock.withLock({ hello }) else { return }
      if remember { host.trust.trust(peer.fingerprint, name: hello.deviceName) }
      lock.withLock { approved = true }
      send(.pairing(.approved))
      if let links = host.links?(), !links.addresses.isEmpty { send(.links(links)) }
      startStreaming(hello)
    }

    func startStreaming(_ hello: Hello) {
      let config = host.configuration
      guard let codec = config.codecs.first(where: { hello.codecs.contains($0) }) else {
        send(.bye(reason: "No video format both devices support."))
        return close()
      }
      let settings = CaptureSettings(
        fps: min(config.fps, Int(hello.maxFPS)), maxDimension: min(config.maxDimension, Int(hello.maxDimension)))
      let source = host.makeSource()
      lock.withLock { self.source = source }
      Task {
        do {
          try await source.start(settings) { [weak self] frame in self?.encode(frame, codec: codec, fps: settings.fps) }
        } catch {
          remoteLog("host", "capture failed: \(error)")
          self.send(.bye(reason: "The host couldn't capture its screen: \(error.localizedDescription)"))
          self.close()
        }
      }
    }

    func encode(_ captured: VideoFrame, codec: VideoCodec, fps: Int) {
      lock.withLock {
        capturedFrames += 1
        if encoder == nil {
          // Start below the ceiling and climb: a first burst at full rate was lost on Wi-Fi.
          if bitrate == 0 { bitrate = min(host.configuration.bitrate, 8_000_000) }
          if host.configuration.scalesResolution {
            scale = RemoteHost.step(for: bitrate, width: captured.width, height: captured.height, fps: fps)
          }
        }
      }
      let frame = scaled(captured)
      lock.lock()
      if closed { lock.unlock(); return }
      if encoder == nil {
        let settings = EncoderSettings(
          codec: codec, width: frame.width, height: frame.height, fps: fps, bitrate: bitrate)
        encoder = try? host.makeEncoder(settings) { [weak self] encoded in self?.sendFrame(encoded) }
      }
      let request = self.request
      self.request = .normal
      let encoder = encoder
      let info = StreamInfo(
        codec: codec, width: UInt16(frame.width), height: UInt16(frame.height), fps: UInt8(fps),
        bitrate: UInt32(host.configuration.bitrate))
      let announce = streamInfo != info
      streamInfo = info
      lock.unlock()
      if announce {
        send(.streamStarted(info))
        host.onStateChange?(.streaming(viewer: lock.withLock { hello?.deviceName } ?? "", info))
      }
      encoder?.encode(frame, request: request)
    }

    func sendFrame(_ frame: EncodedFrame) {
      lock.withLock {
        if frame.isKeyframe { ltrTokens = [:] }
        if let token = frame.ltrToken {
          ltrTokens[frame.index] = token
          if ltrTokens.count > 64, let oldest = ltrTokens.keys.min() { ltrTokens[oldest] = nil }
        }
      }
      if frame.isRecoveryPoint {
        remoteLog("host", "frame \(frame.index) \(frame.isKeyframe ? "keyframe" : "refresh") \(frame.data.count) bytes")
      }
      let (parity, fps, bitrate) = lock.withLock {
        (parity, Int(streamInfo?.fps ?? 60), encoder?.settings.bitrate ?? host.configuration.bitrate)
      }
      let blocks = MediaPacket.packetizeBlocks(
        frame, maxDatagramSize: lock.withLock { connection }.maxDatagramSize, parity: parity)
      lock.withLock {
        sent[frame.index] = blocks
        sentOrder.append(frame.index)
        if sentOrder.count > 90 { sent[sentOrder.removeFirst()] = nil }
      }
      pacer.enqueue(blocks.flatMap(\.packets), interval: 1 / Double(max(fps, 1)), bitrate: bitrate)
    }

    /// A captured frame at the current resolution step.
    func scaled(_ frame: VideoFrame) -> VideoFrame {
      let scale = lock.withLock { () -> Double in
        captureSize = (frame.width, frame.height)
        return self.scale
      }
      let (width, height) = RemoteHost.size(width: frame.width, height: frame.height, scale: scale)
      return scaler.scale(frame, width: width, height: height)
    }

    /// Resends what the viewer asks for, ahead of the queue.
    func resend(_ entries: [NackEntry]) {
      let packets = lock.withLock { () -> [Data] in
        var out: [Data] = []
        for entry in entries {
          guard let blocks = sent[entry.frame] else { continue }
          let chosen = entry.block == NackEntry.wholeFrame ? Array(blocks.indices) : [Int(entry.block)]
          for b in chosen where b < blocks.count {
            let block = blocks[b]
            if entry.shards.isEmpty || entry.block == NackEntry.wholeFrame {
              out += block.packets.prefix(block.dataCount)
            } else {
              out += entry.shards.compactMap { Int($0) < block.packets.count ? block.packets[Int($0)] : nil }
            }
          }
        }
        resentPackets += out.count
        return out
      }
      if !packets.isEmpty { pacer.enqueueFirst(packets) }
    }

    /// A recovery point (`.recovery`: from an acknowledged long-term reference when the encoder has one) or a
    /// keyframe, at most every 200 ms.
    func requestRecovery(_ kind: EncodeRequest) {
      let now = Clock.now()
      let (encoder, frame): ((any VideoEncoder)?, VideoFrame?) = lock.withLock {
        guard kind == .keyframe || now - lastRecovery > 200_000 else { return (nil, nil) }
        lastRecovery = now
        request = kind
        return (encoder, source?.lastFrame)
      }
      // When the screen is still nothing new arrives, so encode the last frame again.
      if let encoder, let frame {
        lock.withLock { request = .normal }
        encoder.encode(scaled(frame), request: kind)
      }
    }

    /// Adapts to the link from the viewer's report each second.
    ///
    /// Sending more than the link carries doesn't lose datagrams at first: they queue (in QUIC and the access point),
    /// frames arrive later and later, and acknowledgements and recovery requests wait behind the video. Wi-Fi adds
    /// its own 25–35 ms of jitter even when nearly idle (an iPad, 2026-10-24), so only loss parity can't cover (over
    /// 8%) or frames queuing 60 ms or more for two seconds in a row cut the bitrate by a fifth; two calm seconds (under
    /// 3% loss and 40 ms) raise it by 15%, up to the configured bitrate. Parity covers the loss that remains: 10% plus
    /// twice the loss rate, at most 35%.
    ///
    /// The bitrate also picks the resolution (`resolutionSteps`): below what the current step needs at the content's
    /// frame rate (`bitsPerPixel`), the next frame is a step smaller; with a quarter more than the next larger step
    /// needs for four seconds in a row, one step larger. Each change is a new encoder session, so a keyframe, and is
    /// announced with `streamStarted`.
    func adapt(to report: LossReport) {
      let now = Clock.now()
      let queue = Int(report.queueDelayMs)
      let loss = report.lossRate
      let (bitrate, parity, encoder, changed) = lock.withLock {
        () -> (Int, Double, (any VideoEncoder)?, Bool) in
        let ceiling = host.configuration.bitrate
        if self.bitrate == 0 { self.bitrate = encoder?.settings.bitrate ?? ceiling }
        let old = self.bitrate
        queuedSeconds = queue >= 60 ? queuedSeconds + 1 : 0
        if loss > 0.08 || queuedSeconds >= 2 {
          calmSeconds = 0
          if now - lastDecrease > 900_000 {
            self.bitrate = max(2_000_000, Int(Double(self.bitrate) * 0.8))
            lastDecrease = now
          }
        } else if loss < 0.03, queue < 40 {
          calmSeconds += 1
          if calmSeconds >= 2 {
            self.bitrate = min(ceiling, Int(Double(self.bitrate) * 1.15))
            calmSeconds = 0
          }
        } else {
          calmSeconds = 0
        }
        self.parity = min(0.35, 0.1 + loss * 2)
        stepResolution()
        return (self.bitrate, self.parity, encoder, self.bitrate != old)
      }
      if changed { encoder?.setBitrate(bitrate) }
      remoteLog(
        "host",
        String(
          format: "loss %.1f%% queue %d ms rtt %d ms, %d repaired %d lost, %d resent datagrams → %.1f Mbps, parity %.0f%%",
          loss * 100, queue, report.roundTripMs, report.repairedFrames, report.lostFrames,
          lock.withLock { () -> Int in defer { resentPackets = 0 }; return resentPackets }, Double(bitrate) / 1_000_000,
          parity * 100))
    }

    /// Moves `scale` a step when the bitrate calls for it (under `lock`, once a second).
    private func stepResolution() {
      recentFrameRates.append(capturedFrames)
      capturedFrames = 0
      if recentFrameRates.count > 5 { recentFrameRates.removeFirst() }
      guard host.configuration.scalesResolution, let size = captureSize else { return }
      let fps = min(max(recentFrameRates.max() ?? 0, 15), Int(streamInfo?.fps ?? 60))
      let fits = RemoteHost.step(for: bitrate, width: size.width, height: size.height, fps: fps)
      let roomy = RemoteHost.step(for: bitrate * 4 / 5, width: size.width, height: size.height, fps: fps)
      let old = scale
      if fits < scale {
        scale = fits
        roomySeconds = 0
      } else if roomy > scale {
        roomySeconds += 1
        if roomySeconds >= 4, let larger = RemoteHost.resolutionSteps.last(where: { $0 > scale }) {
          scale = larger
          roomySeconds = 0
        }
      } else {
        roomySeconds = 0
      }
      if scale != old {
        let (w, h) = RemoteHost.size(width: size.width, height: size.height, scale: scale)
        remoteLog(
          "host",
          String(format: "%.1f Mbps at %d fps: resolution %d×%d", Double(bitrate) / 1_000_000, fps, w, h))
      }
    }

    func send(_ message: ControlMessage) {
      connection.sendMessage(message.encoded())
    }

    func close() {
      remoteLog("host", "closing the session")
      connection.close()
    }

    func teardown() {
      let (source, encoder): ((any CaptureSource)?, (any VideoEncoder)?) = lock.withLock {
        guard !closed else { return (nil, nil) }
        closed = true
        defer { self.source = nil; self.encoder = nil }
        return (self.source, self.encoder)
      }
      pacer.stop()
      lock.withLock { forwarder = nil }
      encoder?.invalidate()
      scaler.invalidate()
      #if os(macOS)
      if let geometry = source?.geometry, geometry.processID == nil {
        (host.injector as? DisplayInjector)?.releaseAll(into: geometry)
        (host.injector as? MacInputInjector)?.display.releaseAll(into: geometry)
      }
      #endif
      if let source { Task { await source.stop() } }
      host.ended(self)
    }
  }
}
