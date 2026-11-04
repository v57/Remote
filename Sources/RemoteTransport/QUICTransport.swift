#if canImport(Network) && canImport(Darwin)
import Foundation
import Network
import OSLog
import RemoteCore
import Security

// QUIC on Network.framework: one QUIC connection per session, a bidirectional stream for control messages and a
// datagram flow for video. Both sides present their DeviceIdentity; the session layer decides whether to trust
// the peer's fingerprint (the TLS layer accepts any certificate and reports it).
//
// Network.framework quirks found in the spike (2026-10-24): the group must be created for streams (isDatagram
// false), and the datagram flow is extracted from it with datagram options; it reaches the server as one more
// "connection", so each flow starts with a magic marker that tells the server which is which.

let debugTransport = remoteDebug
func transportLog(_ message: @autoclosure () -> String) { remoteLog("quic", message()) }

public enum QUICTransport {
  public static let alpn = "v57remote"
  public static let bonjourType = "_v57remote._udp"
  static let streamMagic = Data("RMS1".utf8)
  static let datagramMagic = Data("RDG1".utf8)
  static let maxDatagramFrameSize = 1350

  static func parameters(identity: DeviceIdentity, server: Bool) -> NWParameters {
    let quic = NWProtocolQUIC.Options(alpn: [alpn])
    quic.maxDatagramFrameSize = maxDatagramFrameSize
    quic.idleTimeout = 15_000
    let security = quic.securityProtocolOptions
    sec_protocol_options_set_local_identity(security, sec_identity_create(identity.identity)!)
    sec_protocol_options_set_min_tls_protocol_version(security, .TLSv13)
    if server { sec_protocol_options_set_peer_authentication_required(security, true) }
    sec_protocol_options_set_verify_block(
      security,
      { _, trust, complete in
        // Any certificate is accepted here; the session pins the fingerprint (read back from the metadata).
        let ref = sec_trust_copy_ref(trust).takeRetainedValue()
        complete((SecTrustCopyCertificateChain(ref) as? [SecCertificate])?.isEmpty == false)
      }, DispatchQueue(label: "dev.v57.remote.verify"))
    let parameters = NWParameters(quic: quic)
    parameters.includePeerToPeer = true
    return parameters
  }

  /// Connects to a host. The returned connection reports `.ready` once the control stream is open.
  public static func connect(to endpoint: NWEndpoint, identity: DeviceIdentity) -> any Connection {
    QUICConnection(client: endpoint, identity: identity)
  }

  /// Whether `connection` runs over a wired link (the USB cable, Ethernet).
  public static func usesWiredLink(_ connection: any Connection) -> Bool {
    (connection as? QUICConnection)?.usesWiredLink ?? false
  }
}

final class QUICConnection: Connection, @unchecked Sendable {
  private let queue = DispatchQueue(label: "dev.v57.remote.quic")
  private let identity: DeviceIdentity
  private var group: NWConnectionGroup?
  private var stream: NWConnection?
  private var datagrams: NWConnection?
  private var onEvent: (@Sendable (ConnectionEvent) -> Void)?
  private var peer: PeerIdentity?
  private var receiveBuffer = Data()
  private var closed = false
  private let isServer: Bool
  private var clientEndpoint: NWEndpoint?

  let maxDatagramSize = 1200
  var localFingerprint: String { identity.fingerprint }

  init(client endpoint: NWEndpoint, identity: DeviceIdentity) {
    self.identity = identity
    self.isServer = false
    self.clientEndpoint = endpoint
  }

  /// Connected to a link-local address: over a wired link (Network.framework gives such links no interface type).
  var usesWiredLink: Bool { WiredLinks.isLinkLocal(clientEndpoint) }

  init(server group: NWConnectionGroup, identity: DeviceIdentity) {
    self.identity = identity
    self.isServer = true
    self.group = group
  }

  func start(onEvent: @escaping @Sendable (ConnectionEvent) -> Void) {
    queue.async { [self] in
      self.onEvent = onEvent
      if isServer { startServer() } else { startClient() }
    }
  }

  private func startClient() {
    guard let endpoint = clientEndpoint else { return }
    let params = QUICTransport.parameters(identity: identity, server: false)
    let group = NWConnectionGroup(with: NWMultiplexGroup(to: endpoint), using: params)
    self.group = group
    // A group without these handlers never leaves its initial state (found in the spike).
    group.setReceiveHandler(maximumMessageSize: 65_536, rejectOversizedMessages: true) { _, _, _ in }
    group.newConnectionHandler = { flow in flow.cancel() }
    group.stateUpdateHandler = { [weak self] state in
      transportLog("client group \(state)")
      guard let self else { return }
      switch state {
      case .ready: self.openFlows()
      case .failed(let error): self.finish("connection failed: \(error)")
      case .cancelled: self.finish(nil)
      default: break
      }
    }
    group.start(queue: queue)
  }

  private func openFlows() {
    guard let group, stream == nil else { return }
    let streamOptions = Self.flowOptions(group)
    streamOptions.direction = .bidirectional
    guard let stream = NWConnection(from: group, using: streamOptions) else {
      return finish("couldn't open the control stream")
    }
    self.stream = stream
    stream.stateUpdateHandler = { [weak self] state in
      transportLog("client stream \(state)")
      guard let self else { return }
      switch state {
      case .ready:
        self.receiveStream()
        self.becomeReady()
        self.openDatagrams()
      case .failed(let error): self.finish("control stream failed: \(error)")
      case .cancelled: self.finish(nil)
      default: break
      }
    }
    stream.start(queue: queue)
    stream.send(content: QUICTransport.streamMagic, completion: .idempotent)
  }

  private func openDatagrams() {
    guard let group, datagrams == nil else { return }
    let datagramOptions = Self.flowOptions(group)
    datagramOptions.isDatagram = true
    datagramOptions.maxDatagramFrameSize = QUICTransport.maxDatagramFrameSize
    if let flow = group.extract(connectionTo: nil, using: datagramOptions) {
      datagrams = flow
      flow.stateUpdateHandler = { [weak self] state in
        if case .ready = state { self?.receiveDatagrams() }
      }
      flow.start(queue: queue)
      flow.send(content: QUICTransport.datagramMagic, completion: .idempotent)
    }
  }

  /// Options for a new flow in the group: a copy of the group's own QUIC options. On an iPhone or iPad, a flow with
  /// fresh options can't be cloned from the connection ("could not find protocol to join in existing protocol
  /// stack", network down), though the Mac and the simulator accept them.
  private static func flowOptions(_ group: NWConnectionGroup) -> NWProtocolQUIC.Options {
    group.parameters.defaultProtocolStack.transportProtocol as? NWProtocolQUIC.Options ?? NWProtocolQUIC.Options()
  }

  private func startServer() {
    guard let group else { return }
    group.setReceiveHandler(maximumMessageSize: 65_536, rejectOversizedMessages: true) { _, _, _ in }
    group.newConnectionHandler = { [weak self] flow in
      transportLog("server new flow")
      self?.queue.async { self?.classify(flow) }
    }
    group.stateUpdateHandler = { [weak self] state in
      transportLog("server group \(state)")
      switch state {
      case .failed(let error): self?.finish("connection failed: \(error)")
      case .cancelled: self?.finish(nil)
      default: break
      }
    }
    group.start(queue: queue)
  }

  /// Server side: the first bytes of a new flow say whether it's the control stream or the datagram flow.
  private func classify(_ flow: NWConnection) {
    flow.start(queue: queue)
    flow.receive(minimumIncompleteLength: 4, maximumLength: 65_536) { [weak self] data, _, _, error in
      transportLog("server classify \(data?.count ?? -1) bytes error=\(String(describing: error))")
      guard let self, let data, error == nil else { flow.cancel(); return }
      if data.prefix(4) == QUICTransport.streamMagic, self.stream == nil {
        self.stream = flow
        flow.stateUpdateHandler = { [weak self] state in
          if case .failed(let e) = state { self?.finish("control stream failed: \(e)") }
          if case .cancelled = state { self?.finish(nil) }
        }
        // Ready first: the viewer's hello may already sit behind the magic.
        self.becomeReady()
        self.receiveBuffer.append(data.dropFirst(4))
        self.processBuffer()
        self.receiveStream()
      } else if data.prefix(4) == QUICTransport.datagramMagic, self.datagrams == nil {
        self.datagrams = flow
        self.receiveDatagrams()
      } else {
        flow.cancel()
      }
    }
  }

  private func becomeReady() {
    guard peer == nil else { return }
    guard let cert = peerCertificate() else { return finish("the peer sent no certificate") }
    transportLog("\(isServer ? "server" : "client") ready, peer \(DeviceIdentity.fingerprint(of: cert).prefix(12))")
    let name = SecCertificateCopySubjectSummary(cert) as String? ?? ""
    let identity = PeerIdentity(fingerprint: DeviceIdentity.fingerprint(of: cert), name: name)
    peer = identity
    onEvent?(.ready(identity))
  }

  private func peerCertificate() -> SecCertificate? {
    guard let stream,
      let quic = stream.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata
    else { return nil }
    var leaf: SecCertificate?
    sec_protocol_metadata_access_peer_certificate_chain(quic.securityProtocolMetadata) { cert in
      if leaf == nil { leaf = sec_certificate_copy_ref(cert).takeRetainedValue() }
    }
    return leaf
  }

  // MARK: Control stream (u32 length-prefixed messages)

  private func receiveStream() {
    stream?.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
      guard let self else { return }
      if let data, !data.isEmpty {
        self.receiveBuffer.append(data)
        self.processBuffer()
      }
      if let error { return self.finish("control stream: \(error)") }
      if isComplete { return self.finish(nil) }
      self.receiveStream()
    }
  }

  private func processBuffer() {
    while receiveBuffer.count >= 4 {
      let start = receiveBuffer.startIndex
      let length = receiveBuffer[start..<start + 4].enumerated().reduce(0) { $0 | Int($1.element) << (8 * $1.offset) }
      guard receiveBuffer.count >= 4 + length else { return }
      let message = Data(receiveBuffer[start + 4..<start + 4 + length])
      receiveBuffer.removeSubrange(start..<start + 4 + length)
      onEvent?(.message(message))
    }
  }

  func sendMessage(_ data: Data) {
    var buffer = Data(capacity: data.count + 4)
    withUnsafeBytes(of: UInt32(data.count).littleEndian) { buffer.append(contentsOf: $0) }
    buffer.append(data)
    let framed = buffer
    queue.async { [self] in
      stream?.send(content: framed, completion: .contentProcessed { [weak self] error in
        if let error { self?.finish("send failed: \(error)") }
      })
    }
  }

  // MARK: Datagrams

  // MARK: Debug counters (REMOTE_DEBUG): datagrams per second each way, to tell sender drops from network loss.

  private var sentDatagrams = 0
  private var failedDatagrams = 0
  private var receivedDatagrams = 0
  private var countersTimer: DispatchSourceTimer?

  private func startCounters() {
    guard debugTransport, countersTimer == nil else { return }
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now() + 1, repeating: 1)
    timer.setEventHandler { [weak self] in
      guard let self else { return }
      if self.sentDatagrams + self.receivedDatagrams > 0 {
        transportLog(
          "\(self.isServer ? "server" : "client") datagrams/s sent \(self.sentDatagrams) failed \(self.failedDatagrams) received \(self.receivedDatagrams)")
      }
      self.sentDatagrams = 0
      self.failedDatagrams = 0
      self.receivedDatagrams = 0
    }
    timer.resume()
    countersTimer = timer
  }

  private func receiveDatagrams() {
    startCounters()
    datagrams?.receiveMessage { [weak self] data, _, _, error in
      guard let self else { return }
      if debugTransport { self.receivedDatagrams += 1 }
      if let data, data != QUICTransport.datagramMagic { self.onEvent?(.datagram(data)) }
      if error == nil { self.receiveDatagrams() }
    }
  }

  func sendDatagram(_ data: Data) {
    queue.async { [self] in
      guard debugTransport else { return datagrams?.send(content: data, completion: .idempotent) ?? () }
      sentDatagrams += 1
      datagrams?.send(content: data, completion: .contentProcessed { [weak self] error in
        if error != nil { self?.failedDatagrams += 1 }
      })
    }
  }

  func close() {
    queue.async { [self] in
      finish(nil)
    }
  }

  private func finish(_ reason: String?) {
    guard !closed else { return }
    transportLog("\(isServer ? "server" : "client") closed: \(reason ?? "by this side or cleanly")")
    // Network.framework's own log of the last seconds: the only way to see why a flow failed on an iPhone or iPad.
    if debugTransport, reason != nil, let store = try? OSLogStore(scope: .currentProcessIdentifier) {
      let since = store.position(date: Date().addingTimeInterval(-10))
      for case let entry as OSLogEntryLog in (try? store.getEntries(at: since)) ?? AnySequence([])
      where entry.subsystem == "com.apple.network" {
        print("[nw] \(entry.category) \(entry.composedMessage.prefix(300))")
      }
    }
    closed = true
    countersTimer?.cancel()
    stream?.cancel()
    datagrams?.cancel()
    group?.cancel()
    onEvent?(.closed(reason))
    onEvent = nil
  }
}

/// Accepts sessions on a UDP port, advertised over Bonjour.
public final class QUICListener: Listener, @unchecked Sendable {
  private let queue = DispatchQueue(label: "dev.v57.remote.listener")
  private let identity: DeviceIdentity
  private let serviceName: String?
  private let requestedPort: UInt16
  private let loopbackOnly: Bool
  private var listener: NWListener?
  public private(set) var port: UInt16?

  /// `serviceName` advertises the listener over Bonjour; `port` 0 picks a free one; `loopbackOnly` accepts
  /// connections from this machine only (the simulator, tests), which needs no local network or firewall approval.
  public init(identity: DeviceIdentity, serviceName: String?, port: UInt16 = 0, loopbackOnly: Bool = false) {
    self.identity = identity
    self.serviceName = serviceName
    self.requestedPort = port
    self.loopbackOnly = loopbackOnly
  }

  public func start(onConnection: @escaping @Sendable (any Connection) -> Void) throws {
    let params = QUICTransport.parameters(identity: identity, server: true)
    let port = requestedPort == 0 ? NWEndpoint.Port.any : NWEndpoint.Port(rawValue: requestedPort)!
    let listener: NWListener
    if loopbackOnly {
      params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
      listener = try NWListener(using: params)
    } else {
      listener = try NWListener(using: params, on: port)
    }
    if let serviceName { listener.service = NWListener.Service(name: serviceName, type: QUICTransport.bonjourType) }
    let identity = identity
    listener.newConnectionGroupHandler = { group in
      onConnection(QUICConnection(server: group, identity: identity))
    }
    listener.stateUpdateHandler = { [weak self] state in
      if case .ready = state { self?.port = listener.port?.rawValue }
    }
    self.listener = listener
    listener.start(queue: queue)
  }

  public func stop() {
    listener?.cancel()
    listener = nil
  }
}

#endif
