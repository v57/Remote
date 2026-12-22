#if os(Android)
import Foundation
import RemoteAndroid
import RemoteCore
import RemoteKit
import RemoteTransport

/// The Android side of the app's platform: msquic for QUIC, the identity sealed by the Android Keystore with the approvals
/// beside it in the app's own folder, and MediaCodec for the picture. A viewer only.
enum NativeRemote {
  /// Opens msquic once; the error says why QUIC is missing.
  static let quic: Result<Void, Error> = Result { try MsQUIC.open() }

  static func identity() throws -> QUICIdentity {
    try quic.get()
    return try AndroidIdentity.loadOrCreate(name: Device.name)
  }

  /// Hosts this device paired with.
  static let knownHosts = AndroidIdentity.trustStore(scope: "hosts", file: "trusted-hosts.json", name: Device.name)

  /// A viewer for `host`, connected, whose picture goes into `output`.
  static func viewer(for host: DiscoveredHost, window: UInt32, maxDimension: Int, output: VideoWindow) throws -> RemoteViewer {
    let identity = try identity()
    let (name, port) = (host.hostName, host.port)
    let connection = try MsQUIC.connect(host: name, port: port, identity: identity)
    let viewer = RemoteViewer(
      deviceName: Device.name, connection: connection, trust: knownHosts, hostKey: host.id, maxDimension: maxDimension,
      window: window, codecs: MediaCodecDecoder.codecs,
      makeDecoder: { onFrame, onNeedsKeyframe in
        MediaCodecDecoder(window: output, onFrame: onFrame, onNeedsKeyframe: onNeedsKeyframe)
      })
    viewer.reconnect = { try? MsQUIC.connect(host: name, port: port, identity: identity) }
    return viewer
  }
}
#endif
