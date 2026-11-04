#if os(Windows)
import Foundation
import RemoteCore
import RemoteKit
import RemoteTransport
import RemoteWindows
import WinSDK

/// The Windows side of the app's platform: msquic for QUIC (the copy .NET ships), the identity in the user's
/// certificate store and the approvals in %APPDATA%\v57\Remote (shared with RemoteHostWindows and
/// RemoteViewerWindows), Media Foundation for the picture, and for sharing GDI capture, Media Foundation's H.264
/// encoder and SendInput (`HostController`).
enum NativeRemote {
  /// Loads msquic once; the error says why QUIC is missing.
  static let quic: Result<Void, Error> = Result { try WindowsQUIC.open() }

  static func identity() throws -> WindowsIdentity {
    try quic.get()
    return try WindowsIdentity.loadOrCreate(name: Device.name)
  }

  static let directory = URL(
    fileURLWithPath: ProcessInfo.processInfo.environment["APPDATA"] ?? NSTemporaryDirectory()
  ).appendingPathComponent("v57").appendingPathComponent("Remote")
  /// Hosts this device paired with, as a viewer.
  static let knownHosts = WindowsIdentity.trustStore(scope: "hosts", file: "trusted-hosts.json", name: Device.name)
  /// Viewers this device let in, as a host.
  static let trustedViewers = WindowsIdentity.trustStore(scope: "viewers", file: "trusted-viewers.json", name: Device.name)

  /// A viewer for `host`, connected.
  static func viewer(for host: DiscoveredHost, window: UInt32, maxDimension: Int) throws -> RemoteViewer {
    let identity = try identity()
    let (name, port) = (host.hostName, host.port)
    let connection = try WindowsQUIC.connect(host: name, port: port, identity: identity)
    let viewer = RemoteViewer(
      deviceName: Device.name, connection: connection, trust: knownHosts, hostKey: host.id, maxDimension: maxDimension, window: window,
      codecs: MediaFoundationDecoder.codecs,
      makeDecoder: { onFrame, onNeedsKeyframe in
        MediaFoundationDecoder(onFrame: onFrame, onNeedsKeyframe: onNeedsKeyframe)
      })
    viewer.reconnect = { try? WindowsQUIC.connect(host: name, port: port, identity: identity) }
    return viewer
  }

  // Sharing (the capture and encoder makers run on the host's queues).

  nonisolated static func windows() -> [WindowInfo] { WindowsWindows.list() }

  nonisolated static func displaySource() -> any CaptureSource { GDICaptureSource(window: nil) }

  /// Capture of a window, resolved now; nil when it is gone.
  nonisolated static func windowSource(_ id: UInt32) -> (@Sendable () -> any CaptureSource)? {
    // HWND isn't Sendable: carried as its bits.
    WindowsWindows.window(id).map { UInt(bitPattern: $0) }.map { bits in
      { GDICaptureSource(window: HWND(bitPattern: bits)) }
    }
  }

  static func injector() -> any InputInjector { WindowsInputInjector() }

  nonisolated static func makeEncoder(
    _ settings: EncoderSettings, _ onEncoded: @escaping @Sendable (EncodedFrame) -> Void
  ) throws -> any VideoEncoder {
    try MediaFoundationEncoder(settings: settings, onEncoded: onEncoded)
  }

  static func listen(
    identity: WindowsIdentity, port: UInt16, onConnection: @escaping @Sendable (any Connection) -> Void
  ) throws -> any Listener {
    let listener = WindowsQUICListener(identity: identity, port: port)
    try listener.start(onConnection: onConnection)
    return listener
  }

  // No DNS-SD here yet (PlatformDiscovery has no Windows backend): viewers type this PC's address.
  static func advertise(name: String, port: UInt16) {}
  static func stopAdvertising() {}
}
#endif
