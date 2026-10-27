#if os(Linux)
import Foundation
import Observation
import RemoteCore
import RemoteKit
import RemoteLinux
import RemoteTransport

/// The Linux side of the app's platform: msquic for QUIC, the identity and approvals in ~/.local/share/v57/Remote
/// (shared with RemoteHostLinux and RemoteViewerLinux), libavcodec for the picture.
enum LinuxRemote {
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
      deviceName: Device.name, connection: connection, trust: knownHosts, maxDimension: maxDimension, window: window,
      codecs: FFmpegDecoder.codecs,
      makeDecoder: { onFrame, onNeedsKeyframe in FFmpegDecoder(onFrame: onFrame, onNeedsKeyframe: onNeedsKeyframe) })
    viewer.reconnect = { try? LinuxQUIC.connect(host: name, port: port, identity: identity) }
    return viewer
  }
}

extension WindowInfo {
  /// The window's app (as the Mac's `HostWindow` names it).
  public var appName: String { app }
  /// The window's app and title, for pickers.
  public var displayName: String { title.isEmpty ? app : "\(app) — \(title)" }
}

/// Sharing this computer's X11 desktop: the screen or its windows (X11 capture, x264, XTest input, msquic).
@Observable
public final class HostController {
  public enum Source: String, CaseIterable, Identifiable {
    case display = "Display"
    case window = "One window"
    /// Viewers pick windows, each its own stream; a new one starts with the first window.
    case anyWindow = "Any window"
    /// Apple platforms only (the pattern is drawn with Core Video).
    case testPattern = "Test pattern"
    public var id: String { rawValue }
    public static var allCases: [Source] { [.display, .window, .anyWindow] }
  }

  public static let defaultPort: UInt16 = 47_990

  public private(set) var isSharing = false
  public private(set) var state: RemoteHost.State = .idle
  public private(set) var error: String?
  public var pendingRequest: RemoteHost.PairingRequest?
  public private(set) var trustedViewers: [(fingerprint: String, name: String)] = []
  public var source: Source = .display
  /// The window shared when `source` is `.window`.
  public var windowID: UInt32?
  public private(set) var windows: [WindowInfo] = []
  public private(set) var port: UInt16?
  /// The UDP port to listen on.
  public var listenPort = HostController.defaultPort
  /// Debug builds can approve every viewer, for automated runs.
  public var approvesEveryone = false
  /// The highest bitrate to stream at, bits per second (nil: 8 Mbps).
  public var bitrate: Int?
  /// Advertise on the local network (DNS-SD through the avahi-daemon), so viewers list this machine.
  public var advertises = true
  // Settings the Mac's host has; they change nothing here (no virtual display or background input).
  public var usesVirtualDisplay = false
  public var stressPattern = false
  public var loopbackOnly = false
  public var scalesResolution = false
  public var controlsLikeLocalMouse = true

  private var host: RemoteHost?
  private var listener: LinuxQUICListener?
  private let advertiser = HostAdvertiser()
  private let trust = LinuxRemote.trustedViewers

  public init() {
    reloadTrusted()
  }

  public func reloadWindows() {
    windows = X11Windows.list()
    if let windowID, !windows.contains(where: { $0.id == windowID }) { self.windowID = nil }
  }

  public func start() {
    guard !isSharing else { return }
    error = nil
    do {
      let identity = try LinuxRemote.identity()
      let shared: UInt64?
      switch source {
      case .testPattern:
        error = "The test pattern is shared from a Mac."
        return
      case .display:
        shared = nil
      case .window, .anyWindow:
        if let windowID, let window = X11Windows.window(windowID) {
          shared = window
        } else if source == .window {
          error = "Choose a window to share."
          return
        } else {
          shared = X11Windows.list().first.flatMap { X11Windows.window($0.id) }
        }
      }
      let configuration = RemoteHost.Configuration(
        deviceName: Device.name, fingerprint: identity.fingerprint, codecs: [.h264], bitrate: bitrate ?? 8_000_000,
        fps: 30, maxDimension: 1920, scalesResolution: false)
      let host = RemoteHost(
        configuration: configuration, trust: trust, injector: X11InputInjector(),
        makeSource: { X11CaptureSource(window: shared) },
        makeEncoder: { settings, onEncoded in try X264Encoder(settings: settings, onEncoded: onEncoded) })
      if source == .anyWindow {
        host.windowSources = RemoteHost.WindowSources(
          list: { X11Windows.list() }, make: { id in X11Windows.window(id).map { X11CaptureSource(window: $0) } })
      }
      host.onPairingRequest = { [weak self] request in
        Task { @MainActor in
          guard let self else { return }
          if self.approvesEveryone { request.approve() } else { self.pendingRequest = request }
        }
      }
      host.onStateChange = { [weak self] state in
        Task { @MainActor in
          self?.state = state
          if state == .idle { self?.pendingRequest = nil }
          self?.reloadTrusted()
        }
      }
      let listener = LinuxQUICListener(identity: identity, port: listenPort)
      try listener.start { connection in host.accept(connection) }
      self.host = host
      self.listener = listener
      port = listenPort
      isSharing = true
      if advertises { advertiser.start(name: Device.name, port: listenPort) }
    } catch {
      self.error = "Couldn't start sharing: \(error)"
    }
  }

  public func stop() {
    host?.disconnect()
    listener?.stop()
    advertiser.stop()
    host = nil
    listener = nil
    isSharing = false
    state = .idle
    pendingRequest = nil
  }

  public func revoke(_ fingerprint: String) {
    trust.revoke(fingerprint)
    reloadTrusted()
  }

  private func reloadTrusted() {
    trustedViewers = trust.trusted.map { ($0.key, $0.value) }.sorted { $0.name < $1.name }
  }
}
#endif
