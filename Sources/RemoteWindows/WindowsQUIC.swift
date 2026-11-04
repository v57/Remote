#if os(Windows)
import CRemoteWindows
import Foundation
import RemoteCore
import WinSDK

/// QUIC on Windows through msquic, wire-compatible with `QUICTransport` on Apple platforms: the control stream starts
/// with the magic "RMS1" and the datagram flow with a "RDG1" datagram (Network.framework's flows, see
/// QUICTransport.swift), messages are u32-length-prefixed, and the peer's certificate fingerprint identifies it.
public enum WindowsQUIC {
  public static let alpn = "v57remote"
  static let streamMagic = Data("RMS1".utf8)
  static let datagramMagic = Data("RDG1".utf8)

  /// Loads msquic.dll: next to the program, else the copy in the .NET runtime package.
  public static func open() throws {
    var candidates = [URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("msquic.dll").path]
    let nuget = (ProcessInfo.processInfo.environment["USERPROFILE"] ?? "C:\\Users\\Default") + "\\.nuget\\packages"
    if let runtimes = try? FileManager.default.contentsOfDirectory(atPath: nuget + "\\microsoft.netcore.app.runtime.win-arm64") {
      for version in runtimes.sorted().reversed() {
        candidates.append(nuget + "\\microsoft.netcore.app.runtime.win-arm64\\\(version)\\runtimes\\win-arm64\\native\\msquic.dll")
      }
    }
    candidates.append("msquic.dll")
    var last: Int32 = -1
    for path in candidates where path == "msquic.dll" || FileManager.default.fileExists(atPath: path) {
      last = path.withCString(encodedAs: UTF16.self) { rw_quic_open($0) }
      if last == 0 {
        remoteLog("quic", "msquic from \(path)")
        return
      }
    }
    throw WindowsError.quic(last)
  }

  /// Connects to a host (a viewer on Windows).
  public static func connect(host: String, port: UInt16, identity: WindowsIdentity) throws -> any Connection {
    var status: Int32 = 0
    guard let connection = rw_quic_connect(host, port, alpn, identity.certificate, &status) else {
      throw WindowsError.quic(status)
    }
    return WindowsQUICConnection(connection, isServer: false, localFingerprint: identity.fingerprint)
  }
}

public enum WindowsError: Error, CustomStringConvertible {
  case quic(Int32)
  case identity(String)
  case encoder(Int32)

  public var description: String {
    switch self {
    case .quic(let status): "QUIC failed: 0x\(String(UInt32(bitPattern: status), radix: 16))"
    case .identity(let message): "No device identity: \(message)"
    case .encoder(let status): "No H.264 encoder: 0x\(String(UInt32(bitPattern: status), radix: 16))"
    }
  }
}

final class WindowsQUICConnection: Connection, @unchecked Sendable {
  private let connection: OpaquePointer
  private let isServer: Bool
  private let queue = DispatchQueue(label: "dev.v57.remote.windows-quic")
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
    rw_conn_set_callbacks(
      connection, RWConnCallbacks(ready: readyCallback, stream: streamCallback, datagram: datagramCallback, closed: closedCallback),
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
        // A Windows viewer opens the flows the way Network.framework's host expects them.
        sentMagic = true
        send(WindowsQUIC.streamMagic)
        WindowsQUIC.datagramMagic.withUnsafeBytes { _ = rw_conn_send_datagram(connection, $0.baseAddress, $0.count) }
      }
      emit(.ready(PeerIdentity(fingerprint: SHA256Digest.hex(certificate), name: name)))
    }
  }

  fileprivate func received(stream data: Data) {
    queue.async { [self] in
      buffer.append(data)
      if isServer, !sawStreamMagic {
        guard buffer.count >= 4 else { return }
        guard buffer.prefix(4) == WindowsQUIC.streamMagic else {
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
    guard data != WindowsQUIC.datagramMagic else { return }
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
    queue.async { [self, framed] in send(framed) }
  }

  private func send(_ data: Data) {
    data.withUnsafeBytes { _ = rw_conn_send_stream(connection, $0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
  }

  func sendDatagram(_ data: Data) {
    data.withUnsafeBytes { _ = rw_conn_send_datagram(connection, $0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
  }

  func close() { rw_conn_close(connection) }
}

private func connection(_ context: UnsafeMutableRawPointer?) -> WindowsQUICConnection {
  Unmanaged<WindowsQUICConnection>.fromOpaque(context!).takeUnretainedValue()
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
public final class WindowsQUICListener: Listener, @unchecked Sendable {
  private let identity: WindowsIdentity
  private let requestedPort: UInt16
  private var listener: OpaquePointer?
  private var onConnection: (@Sendable (any Connection) -> Void)?
  public private(set) var port: UInt16?

  public init(identity: WindowsIdentity, port: UInt16) {
    self.identity = identity
    self.requestedPort = port
  }

  public func start(onConnection: @escaping @Sendable (any Connection) -> Void) throws {
    self.onConnection = onConnection
    var status: Int32 = 0
    let context = Unmanaged.passRetained(self).toOpaque()
    guard let listener = rw_quic_listen(requestedPort, WindowsQUIC.alpn, identity.certificate, acceptCallback, context, &status)
    else {
      Unmanaged<WindowsQUICListener>.fromOpaque(context).release()
      throw WindowsError.quic(status)
    }
    self.listener = listener
    port = requestedPort
  }

  fileprivate func accept(_ connection: OpaquePointer) {
    onConnection?(WindowsQUICConnection(connection, isServer: true, localFingerprint: identity.fingerprint))
  }

  public func stop() {
    if let listener { rw_quic_listener_close(listener) }
    listener = nil
  }
}

private let acceptCallback: @convention(c) (UnsafeMutableRawPointer?, OpaquePointer?) -> Void = { context, connection in
  guard let context, let connection else { return }
  Unmanaged<WindowsQUICListener>.fromOpaque(context).takeUnretainedValue().accept(connection)
}
#endif
