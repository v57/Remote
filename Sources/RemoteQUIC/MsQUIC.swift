#if os(Linux) || os(Android)
import CRemoteQUIC
import Foundation
import RemoteCore

/// QUIC on Linux and Android through msquic, wire-compatible with `QUICTransport` on Apple platforms: the control stream starts
/// with the magic "RMS1" and the datagram flow with a "RDG1" datagram (Network.framework's flows, see
/// QUICTransport.swift), messages are u32-length-prefixed, and the peer's certificate fingerprint identifies it.
public enum MsQUIC {
  public static let alpn = "v57remote"
  static let streamMagic = Data("RMS1".utf8)
  static let datagramMagic = Data("RDG1".utf8)

  /// Loads libmsquic.so.2: next to the program, else from the library path (Microsoft's libmsquic package). Android has
  /// it built in.
  public static func open() throws {
    #if os(Android)
    let status = rl_quic_open(nil)
    guard status == 0 else { throw QUICError.quic(status) }
    #else
    let beside = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
      .appendingPathComponent("libmsquic.so.2").path
    var last: Int32 = -1
    for path in [beside, "libmsquic.so.2"] where path == "libmsquic.so.2" || FileManager.default.fileExists(atPath: path) {
      last = rl_quic_open(path)
      if last == 0 {
        remoteLog("quic", "msquic from \(path)")
        return
      }
    }
    throw QUICError.quic(last)
    #endif
  }

  /// Connects to a host, as a viewer.
  public static func connect(host: String, port: UInt16, identity: QUICIdentity) throws -> any Connection {
    var status: Int32 = 0
    let connection = identity.withCredential { rl_quic_connect(host, port, alpn, $0, &status) }
    guard let connection else { throw QUICError.quic(status) }
    return MsQUICConnection(connection, isServer: false, localFingerprint: identity.fingerprint)
  }
}

public enum QUICError: Error, CustomStringConvertible {
  case quic(Int32)
  case identity(String)

  public var description: String {
    switch self {
    case .quic(let status): "QUIC failed: 0x\(String(UInt32(bitPattern: status), radix: 16))"
    case .identity(let message): "No device identity: \(message)"
    }
  }
}

final class MsQUICConnection: Connection, @unchecked Sendable {
  private let connection: OpaquePointer
  private let isServer: Bool
  private let queue = DispatchQueue(label: "dev.v57.remote.msquic")
  private var onEvent: (@Sendable (ConnectionEvent) -> Void)?
  private var pending: [ConnectionEvent] = []
  private var buffer = Data()
  private var sawStreamMagic = false
  private var sentMagic = false
  private var finished = false
  let maxDatagramSize = 1200
  let localFingerprint: String

  init(_ connection: OpaquePointer, isServer: Bool, localFingerprint: String) {
    self.connection = connection
    self.isServer = isServer
    self.localFingerprint = localFingerprint
    // Retained until the connection reports it closed.
    let context = Unmanaged.passRetained(self).toOpaque()
    rl_conn_set_callbacks(
      connection, RLConnCallbacks(ready: readyCallback, stream: streamCallback, datagram: datagramCallback, closed: closedCallback),
      context)
  }

  func start(onEvent: @escaping @Sendable (ConnectionEvent) -> Void) {
    queue.async { [self] in
      self.onEvent = onEvent
      for event in pending { onEvent(event) }
      pending.removeAll()
    }
  }

  /// On the queue.
  fileprivate func emit(_ event: ConnectionEvent) {
    if let onEvent { onEvent(event) } else { pending.append(event) }
  }

  fileprivate func ready(certificate: Data, name: String) {
    queue.async { [self] in
      if !isServer, !sentMagic {
        // A viewer opens the flows the way Network.framework's host expects them.
        sentMagic = true
        send(MsQUIC.streamMagic)
        MsQUIC.datagramMagic.withUnsafeBytes { _ = rl_conn_send_datagram(connection, $0.baseAddress, $0.count) }
      }
      emit(.ready(PeerIdentity(fingerprint: SHA256Digest.hex(certificate), name: name)))
    }
  }

  fileprivate func received(stream data: Data) {
    queue.async { [self] in
      buffer.append(data)
      if isServer, !sawStreamMagic {
        guard buffer.count >= 4 else { return }
        guard buffer.prefix(4) == MsQUIC.streamMagic else {
          emit(.closed("the control stream didn't start with RMS1"))
          return close()
        }
        sawStreamMagic = true
        buffer.removeFirst(4)
      }
      while buffer.count >= 4 {
        let start = buffer.startIndex
        let length = buffer[start..<start + 4].enumerated().reduce(0) { $0 | Int($1.element) << (8 * $1.offset) }
        guard buffer.count >= 4 + length else { return }
        let message = Data(buffer[start + 4..<start + 4 + length])
        buffer.removeSubrange(start..<start + 4 + length)
        emit(.message(message))
      }
    }
  }

  fileprivate func received(datagram data: Data) {
    guard data != MsQUIC.datagramMagic else { return }
    queue.async { [self] in emit(.datagram(data)) }
  }

  fileprivate func closed(reason: String?) {
    queue.async { [self] in
      guard !finished else { return }
      finished = true
      emit(.closed(reason))
      Unmanaged.passUnretained(self).release()
    }
  }

  func sendMessage(_ data: Data) {
    var framed = Data(capacity: data.count + 4)
    withUnsafeBytes(of: UInt32(data.count).littleEndian) { framed.append(contentsOf: $0) }
    framed.append(data)
    queue.async { [self, framed] in
      // Before a viewer's stream is open there's nothing to send on, as on Apple platforms: the session repeats its
      // settings once it starts. Sent anyway, it would come ahead of the magic and the host would drop the stream.
      guard isServer || sentMagic else { return }
      send(framed)
    }
  }

  private func send(_ data: Data) {
    data.withUnsafeBytes { _ = rl_conn_send_stream(connection, $0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
  }

  func sendDatagram(_ data: Data) {
    data.withUnsafeBytes { _ = rl_conn_send_datagram(connection, $0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
  }

  func close() { rl_conn_close(connection) }
}

private func connection(_ context: UnsafeMutableRawPointer?) -> MsQUICConnection {
  Unmanaged<MsQUICConnection>.fromOpaque(context!).takeUnretainedValue()
}

private let readyCallback: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<UInt8>?, Int, UnsafePointer<CChar>?) -> Void = {
  context, certificate, length, name in
  let der = certificate.map { Data(bytes: $0, count: length) } ?? Data()
  connection(context).ready(certificate: der, name: name.map { String(cString: $0) } ?? "")
}

private let streamCallback: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<UInt8>?, Int) -> Void = {
  context, data, length in
  guard let data else { return }
  connection(context).received(stream: Data(bytes: data, count: length))
}

private let datagramCallback: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<UInt8>?, Int) -> Void = {
  context, data, length in
  guard let data else { return }
  connection(context).received(datagram: Data(bytes: data, count: length))
}

private let closedCallback: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> Void = { context, reason in
  connection(context).closed(reason: reason.map { String(cString: $0) })
}

/// Accepts sessions on a UDP port.
public final class MsQUICListener: Listener, @unchecked Sendable {
  private let identity: QUICIdentity
  private let requestedPort: UInt16
  private var listener: OpaquePointer?
  private var onConnection: (@Sendable (any Connection) -> Void)?
  public private(set) var port: UInt16?

  public init(identity: QUICIdentity, port: UInt16) {
    self.identity = identity
    self.requestedPort = port
  }

  public func start(onConnection: @escaping @Sendable (any Connection) -> Void) throws {
    self.onConnection = onConnection
    var status: Int32 = 0
    let context = Unmanaged.passRetained(self).toOpaque()
    let listener = identity.withCredential {
      rl_quic_listen(requestedPort, MsQUIC.alpn, $0, acceptCallback, context, &status)
    }
    guard let listener else {
      Unmanaged<MsQUICListener>.fromOpaque(context).release()
      throw QUICError.quic(status)
    }
    self.listener = listener
    port = requestedPort
  }

  fileprivate func accept(_ connection: OpaquePointer) {
    onConnection?(MsQUICConnection(connection, isServer: true, localFingerprint: identity.fingerprint))
  }

  public func stop() {
    if let listener { rl_quic_listener_close(listener) }
    listener = nil
  }
}

private let acceptCallback: @convention(c) (UnsafeMutableRawPointer?, OpaquePointer?) -> Void = { context, connection in
  guard let context, let connection else { return }
  Unmanaged<MsQUICListener>.fromOpaque(context).takeUnretainedValue().accept(connection)
}
#endif
