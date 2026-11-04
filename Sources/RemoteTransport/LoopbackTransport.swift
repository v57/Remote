import Foundation
import RemoteCore

/// Two in-process connections wired to each other, for tests and for measuring the other layers without a network.
/// `datagramLoss` drops that fraction of datagrams, both ways.
public enum LoopbackTransport {
  public static func pair(
    datagramLoss: Double = 0, hostName: String = "host", viewerName: String = "viewer",
    viewerFingerprint: String = "loopback-viewer", hostFingerprint: String = "loopback-host"
  ) -> (host: any Connection, viewer: any Connection) {
    let host = LoopbackConnection(identity: PeerIdentity(fingerprint: hostFingerprint, name: hostName), loss: datagramLoss)
    let viewer = LoopbackConnection(
      identity: PeerIdentity(fingerprint: viewerFingerprint, name: viewerName), loss: datagramLoss)
    host.peer = viewer
    viewer.peer = host
    return (host, viewer)
  }

  /// The link fails under both ends (as an unplugged cable can).
  public static func fail(_ connection: any Connection) {
    guard let c = connection as? LoopbackConnection else { return }
    c.fail("link down")
    c.peer?.fail("link down")
  }

  /// The link goes silent without failing (as an unplugged cable usually does: the connection just waits).
  public static func cut(_ connection: any Connection) {
    guard let c = connection as? LoopbackConnection else { return }
    c.isCut = true
    c.peer?.isCut = true
  }
}

final class LoopbackConnection: Connection, @unchecked Sendable {
  let queue = DispatchQueue(label: "dev.v57.remote.loopback")
  let identity: PeerIdentity
  let loss: Double
  weak var peer: LoopbackConnection?
  private var onEvent: (@Sendable (ConnectionEvent) -> Void)?
  private var pending: [ConnectionEvent] = []
  private var closed = false
  let maxDatagramSize = 1200
  var localFingerprint: String { identity.fingerprint }

  init(identity: PeerIdentity, loss: Double) {
    self.identity = identity
    self.loss = loss
  }

  func start(onEvent: @escaping @Sendable (ConnectionEvent) -> Void) {
    queue.async { [self] in
      self.onEvent = onEvent
      if let peer { onEvent(.ready(peer.identity)) }
      for e in pending { onEvent(e) }
      pending.removeAll()
    }
  }

  nonisolated(unsafe) var isCut = false

  func fail(_ reason: String) {
    queue.async { [self] in
      guard !closed else { return }
      closed = true
      onEvent?(.closed(reason))
    }
  }

  fileprivate func deliver(_ event: ConnectionEvent) {
    if isCut, case .closed = event {} else if isCut { return }
    queue.async { [self] in
      guard !closed else { return }
      if let onEvent { onEvent(event) } else { pending.append(event) }
    }
  }

  func sendMessage(_ data: Data) { peer?.deliver(.message(data)) }

  func sendDatagram(_ data: Data) {
    if loss > 0, Double.random(in: 0..<1) < loss { return }
    peer?.deliver(.datagram(data))
  }

  func close() {
    queue.async { [self] in
      guard !closed else { return }
      onEvent?(.closed(nil))
      closed = true
      peer?.deliver(.closed(nil))
    }
  }
}
