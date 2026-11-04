#if os(Linux)
import Foundation
import RemoteCore
import RemoteKit
import RemoteLinux
import RemoteTransport

/// The Linux side of the app's platform: msquic for QUIC, the identity and approvals in ~/.local/share/v57/Remote
/// (shared with RemoteHostLinux and RemoteViewerLinux), libavcodec for the picture, and for sharing X11 capture,
/// x264 and XTest (`HostController`).
enum NativeRemote {
  /// Loads msquic once; the error says why QUIC is missing.
  static let quic: Result<Void, Error> = Result { try LinuxQUIC.open() }

  static func identity() throws -> LinuxIdentity {
    try quic.get()
    return try LinuxIdentity.loadOrCreate(name: Device.name)
  }

  /// Hosts this device paired with, as a viewer.
  static let knownHosts = FileTrustStore(url: LinuxIdentity.directory.appendingPathComponent("trusted-hosts.json"))
  /// Viewers this device let in, as a host.
  static let trustedViewers = FileTrustStore(
    url: LinuxIdentity.directory.appendingPathComponent("trusted-viewers.json"))

  /// A viewer for `host`, connected.
  static func viewer(for host: DiscoveredHost, window: UInt32, maxDimension: Int) throws -> RemoteViewer {
    let identity = try identity()
    let (name, port) = (host.hostName, host.port)
    let connection = try LinuxQUIC.connect(host: name, port: port, identity: identity)
    let viewer = RemoteViewer(
      deviceName: Device.name, connection: connection, trust: knownHosts, hostKey: host.id, maxDimension: maxDimension, window: window,
      codecs: FFmpegDecoder.codecs,
      makeDecoder: { onFrame, onNeedsKeyframe in FFmpegDecoder(onFrame: onFrame, onNeedsKeyframe: onNeedsKeyframe) })
    viewer.reconnect = { try? LinuxQUIC.connect(host: name, port: port, identity: identity) }
    return viewer
  }

  // Sharing (the capture and encoder makers run on the host's queues).

  nonisolated static func windows() -> [WindowInfo] { X11Windows.list() }

  nonisolated static func displaySource() -> any CaptureSource { X11CaptureSource(window: nil) }

  /// Capture of a window, resolved now; nil when it is gone.
  nonisolated static func windowSource(_ id: UInt32) -> (@Sendable () -> any CaptureSource)? {
    guard let window = X11Windows.window(id) else { return nil }
    return { X11CaptureSource(window: window) }
  }

  static func injector() -> any InputInjector { X11InputInjector() }

  nonisolated static func makeEncoder(
    _ settings: EncoderSettings, _ onEncoded: @escaping @Sendable (EncodedFrame) -> Void
  ) throws -> any VideoEncoder {
    try X264Encoder(settings: settings, onEncoded: onEncoded)
  }

  static func listen(
    identity: LinuxIdentity, port: UInt16, onConnection: @escaping @Sendable (any Connection) -> Void
  ) throws -> any Listener {
    let listener = LinuxQUICListener(identity: identity, port: port)
    try listener.start(onConnection: onConnection)
    return listener
  }

  /// DNS-SD through the avahi-daemon, so viewers list this machine.
  private static let advertiser = HostAdvertiser()
  static func advertise(name: String, port: UInt16) { advertiser.start(name: name, port: port) }
  static func stopAdvertising() { advertiser.stop() }
}
#endif
