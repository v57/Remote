#if os(Linux) || os(Windows)
import Foundation
import Observation
import RemoteCore
import RemoteKit
import RemoteTransport

// The app's sharing on Linux and Windows (v57's SwiftUI): one controller over the platform's pieces, `NativeRemote`
// (LinuxHost.swift: X11 capture, x264, XTest, msquic; WindowsHost.swift: GDI capture, Media Foundation, SendInput,
// msquic).

extension WindowInfo {
  /// The window's app (as the Mac's `HostWindow` names it).
  public var appName: String { app }
  /// The window's app and title, for pickers.
  public var displayName: String { title.isEmpty ? app : "\(app) — \(title)" }
}

/// Sharing this computer's desktop: the screen or its windows.
@Observable
public final class HostController {
  public enum Source: String, CaseIterable, Identifiable {
    case display = "Display"
    case window = "One window"
    /// Viewers pick windows, each its own stream; a new one starts with the first window.
    case anyWindow = "Any window"
    /// Apple platforms only (the pattern is drawn with Core Video).
    case testPattern = "Test pattern"
    case demo = "Demo app"
    public var id: String { rawValue }
    public static var allCases: [Source] { [.display, .window, .anyWindow] }
  }

  public static let defaultPort: UInt16 = 47_990

  public private(set) var isSharing = false
  public private(set) var state: RemoteHost.State = .idle
  public private(set) var error: String?
  /// The devices waiting for the user's answer.
  public let pairing = PairingPrompt()
  public private(set) var trustedViewers: [(fingerprint: String, name: String, grant: Grant)] = []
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
  /// Advertise on the local network (DNS-SD), so viewers list this machine (where the platform can).
  public var advertises = true
  // Settings the Mac's host has; they change nothing here (no virtual display or background input).
  public var usesVirtualDisplay = false
  public var capturesMenus = false
  public var stressPattern = false
  public var loopbackOnly = false
  public var scalesResolution = false
  public var controlsLikeLocalMouse = true
  public var agentToken: String?
  public var hostTools = false

  private var host: RemoteHost?
  private var listener: (any Listener)?
  private let trust = NativeRemote.trustedViewers

  public init() {
    reloadTrusted()
  }

  public func reloadWindows() {
    windows = NativeRemote.windows()
    if let windowID, !windows.contains(where: { $0.id == windowID }) { self.windowID = nil }
  }

  public func start() {
    guard !isSharing else { return }
    error = nil
    do {
      let identity = try NativeRemote.identity()
      let makeSource: @Sendable () -> any CaptureSource
      switch source {
      case .testPattern, .demo:
        error = "The \(source == .demo ? "demo app" : "test pattern") is shared from a Mac."
        return
      case .display:
        makeSource = { NativeRemote.displaySource() }
      case .window, .anyWindow:
        // The window as it is now (a closed one is never replaced by the screen).
        if let windowID, let window = NativeRemote.windowSource(windowID) {
          makeSource = window
        } else if source == .window {
          error = "Choose a window to share."
          return
        } else if let first = NativeRemote.windows().first.flatMap({ NativeRemote.windowSource($0.id) }) {
          makeSource = first
        } else {
          error = "There's no window to share."
          return
        }
      }
      var configuration = RemoteHost.Configuration(
        deviceName: Device.name, codecs: [.h264], bitrate: bitrate ?? 8_000_000,
        fps: 30, maxDimension: 1920, scalesResolution: false)
      configuration.agentToken = agentToken
      configuration.hostTools = hostTools
      let host = RemoteHost(
        configuration: configuration, trust: trust, injector: NativeRemote.injector(), makeSource: makeSource,
        makeEncoder: NativeRemote.makeEncoder)
      if source == .anyWindow {
        host.windowSources = RemoteHost.WindowSources(
          list: { NativeRemote.windows() }, make: { id in NativeRemote.windowSource(id)?() })
      }
      host.onPairingRequest = { [weak self] request in
        Task { @MainActor in
          guard let self else { return }
          if self.approvesEveryone { request.approveOnce() } else { self.pairing.add(request) }
        }
      }
      host.onPairingWithdrawn = { [weak self] id in Task { @MainActor in self?.pairing.withdraw(id) } }
      host.onStateChange = { [weak self] state in
        Task { @MainActor in
          self?.state = state
          if state == .idle { self?.pairing.clear() }
          self?.reloadTrusted()
        }
      }
      let listener = try NativeRemote.listen(identity: identity, port: listenPort) { connection in
        host.accept(connection)
      }
      self.host = host
      self.listener = listener
      port = listenPort
      isSharing = true
      if advertises { NativeRemote.advertise(name: Device.name, port: listenPort) }
    } catch {
      self.error = "Couldn't start sharing: \(error)"
    }
  }

  public func stop() {
    host?.disconnect()
    listener?.stop()
    NativeRemote.stopAdvertising()
    host = nil
    listener = nil
    isSharing = false
    state = .idle
    pairing.clear()
  }

  public func revoke(_ fingerprint: String) {
    trust.revoke(fingerprint)
    host?.disconnect(viewer: fingerprint)
    reloadTrusted()
  }

  /// Changes what an approved viewer may do, at once if it's connected.
  public func setGrant(_ grant: Grant, for fingerprint: String) {
    Device.whileSigning("remember what this viewer may do") { [self] in
      if var entry = trust.entry(fingerprint) {
        entry.grant = grant
        trust.save(entry)
      }
      host?.setGrant(grant, viewer: fingerprint)
      reloadTrusted()
    }
  }

  private func reloadTrusted() {
    trustedViewers = trust.entries.map { ($0.fingerprint, $0.name, $0.grant) }.sorted { $0.name < $1.name }
  }
}
#endif
