import Foundation

/// Who is on the other end, as proven by the transport's handshake.
public struct PeerIdentity: Sendable, Hashable {
  /// Hex SHA-256 of the peer's certificate (or of its key, for transports without certificates).
  public var fingerprint: String
  public var name: String

  public init(fingerprint: String, name: String) {
    self.fingerprint = fingerprint
    self.name = name
  }
}

public enum ConnectionEvent: Sendable {
  case ready(PeerIdentity)
  /// One message from the reliable, ordered channel.
  case message(Data)
  /// One unreliable datagram.
  case datagram(Data)
  case closed(String?)
}

/// A session link with a reliable ordered channel and an unreliable datagram channel.
public protocol Connection: AnyObject, Sendable {
  /// Set before `start`. Called on the transport's queue.
  func start(onEvent: @escaping @Sendable (ConnectionEvent) -> Void)
  func sendMessage(_ data: Data)
  func sendDatagram(_ data: Data)
  /// The largest datagram payload that's safe to send.
  var maxDatagramSize: Int { get }
  /// This side's own certificate fingerprint: what the peer sees as `PeerIdentity.fingerprint`.
  var localFingerprint: String { get }
  func close()
}

public protocol Listener: AnyObject, Sendable {
  func start(onConnection: @escaping @Sendable (any Connection) -> Void) throws
  /// The bound port, once started.
  var port: UInt16? { get }
  func stop()
}
