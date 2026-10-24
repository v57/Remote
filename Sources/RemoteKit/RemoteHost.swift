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
    /// This host's certificate fingerprint, for the pairing code.
    public var fingerprint: String

    public init(
      deviceName: String, fingerprint: String, codecs: [VideoCodec] = [.hevc, .h264], bitrate: Int = 20_000_000,
      fps: Int = 60, maxDimension: Int = 2560
    ) {
      self.deviceName = deviceName
      self.fingerprint = fingerprint
      self.codecs = codecs
      self.bitrate = bitrate
      self.fps = fps
      self.maxDimension = maxDimension
    }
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

  /// Takes a new connection. A second viewer is turned away while one is connected.
  public func accept(_ connection: any Connection) {
    let session = Session(host: self, connection: connection)
    let accepted = lock.withLock { () -> Bool in
      guard self.session == nil else { return false }
      self.session = session
      return true
    }
    if accepted {
      session.start()
    } else {
      // Say why once the link is up (a QUIC stream exists only then), then hang up.
      let name = configuration.deviceName
      connection.start { event in
        guard case .ready = event else { return }
        connection.sendMessage(ControlMessage.bye(reason: "\(name) is already shared with another device.").encoded())
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { connection.close() }
      }
    }
  }

  public func disconnect() {
    lock.withLock { session }?.close()
  }

  fileprivate func ended(_ session: Session) {
    lock.withLock { if self.session === session { self.session = nil } }
    onStateChange?(.idle)
  }

  // MARK: - One viewer

  fileprivate final class Session: @unchecked Sendable {
    // Strong on purpose: the host drops the session when it ends, which breaks the cycle.
    let host: RemoteHost
    let connection: any Connection
    let lock = NSLock()
    var peer: PeerIdentity?
    var hello: Hello?
    var approved = false
    var source: (any CaptureSource)?
    var encoder: (any VideoEncoder)?
    var forceKeyframe = false
    var lastForcedKeyframe: UInt64 = 0
    var streamInfo: StreamInfo?
    var closed = false

    init(host: RemoteHost, connection: any Connection) {
      self.host = host
      self.connection = connection
    }

    func start() {
      connection.start { [weak self] event in self?.handle(event) }
    }

    func handle(_ event: ConnectionEvent) {
      switch event {
      case .ready(let identity):
        lock.withLock { peer = identity }
      case .message(let data):
        guard let message = try? ControlMessage(decoding: data) else { return }
        handle(message)
      case .datagram:
        break
      case .closed:
        teardown()
      }
    }

    func handle(_ message: ControlMessage) {
      switch message {
      case .hello(let viewerHello):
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
        requestKeyframe()
      case .input(let event):
        guard lock.withLock({ approved }), let geometry = lock.withLock({ source })?.geometry else { return }
        host.injector.inject(event, into: geometry)
      case .ping(let t):
        send(.pong(t))
      case .bye:
        close()
      case .pairing, .streamStarted, .pong:
        break
      }
    }

    func approve(remember: Bool) {
      guard let peer = lock.withLock({ peer }), let hello = lock.withLock({ hello }) else { return }
      if remember { host.trust.trust(peer.fingerprint, name: hello.deviceName) }
      lock.withLock { approved = true }
      send(.pairing(.approved))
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

    func encode(_ frame: VideoFrame, codec: VideoCodec, fps: Int) {
      lock.lock()
      if closed { lock.unlock(); return }
      if encoder == nil {
        let settings = EncoderSettings(
          codec: codec, width: frame.width, height: frame.height, fps: fps, bitrate: host.configuration.bitrate)
        encoder = try? host.makeEncoder(settings) { [weak self] encoded in self?.sendFrame(encoded) }
      }
      let force = forceKeyframe
      forceKeyframe = false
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
      encoder?.encode(frame, forceKeyframe: force)
    }

    func sendFrame(_ frame: EncodedFrame) {
      for packet in MediaPacket.packetize(frame, maxDatagramSize: connection.maxDatagramSize) {
        connection.sendDatagram(packet)
      }
    }

    func requestKeyframe() {
      let now = Clock.now()
      let (encoder, frame): ((any VideoEncoder)?, VideoFrame?) = lock.withLock {
        guard now - lastForcedKeyframe > 200_000 else { return (nil, nil) }
        lastForcedKeyframe = now
        forceKeyframe = true
        return (encoder, source?.lastFrame)
      }
      // When the screen is still nothing new arrives, so encode the last frame again as a keyframe.
      if let encoder, let frame {
        lock.withLock { forceKeyframe = false }
        encoder.encode(frame, forceKeyframe: true)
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
      encoder?.invalidate()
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
