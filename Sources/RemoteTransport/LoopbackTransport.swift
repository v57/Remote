import Foundation
import RemoteCore

/// Two in-process connections wired to each other, for tests and for measuring the other layers without a network.
/// `datagramLoss` drops that fraction of datagrams, both ways.
public enum LoopbackTransport {
  public static func pair(datagramLoss: Double = 0, hostName: String = "host", viewerName: String = "viewer")
    -> (host: any Connection, viewer: any Connection)
  {
    let host = LoopbackConnection(identity: PeerIdentity(fingerprint: "loopback-host", name: hostName), loss: datagramLoss)
    let viewer = LoopbackConnection(
      identity: PeerIdentity(fingerprint: "loopback-viewer", name: viewerName), loss: datagramLoss)
    host.peer = viewer
    viewer.peer = host
    return (host, viewer)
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

  fileprivate func deliver(_ event: ConnectionEvent) {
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
