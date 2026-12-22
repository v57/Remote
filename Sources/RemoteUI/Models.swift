import Foundation
import Observation
import RemoteCapture
import RemoteCore
import RemoteInput
import RemoteKit
import RemoteTransport

#if !os(Linux) && !os(Windows) && !os(Android)
import RemoteVault
#endif
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#elseif os(Android)
import SwiftUIPortability
#endif

/// This device's name and long-lived identity, shared by the host and the viewer.
enum Device {
  static var name: String {
    #if os(macOS)
    Host.current().localizedName ?? "Mac"
    #elseif canImport(UIKit)
    UIDevice.current.name
    #elseif os(Windows)
    ProcessInfo.processInfo.environment["COMPUTERNAME"] ?? ProcessInfo.processInfo.hostName
    #elseif os(Android)
    AndroidDevice.name
    #else
    ProcessInfo.processInfo.hostName
    #endif
  }

  #if canImport(Security)
  static func identity() throws -> DeviceIdentity {
    #if DEBUG
    // For trying a signed build's keychain: `-RemoteIdentityLabel` keeps the real identity out of it, and
    // `-RemoteResetIdentity YES` removes that one and quits.
    if let label = UserDefaults.standard.string(forKey: "RemoteIdentityLabel") {
      if UserDefaults.standard.bool(forKey: "RemoteResetIdentity") {
        DeviceIdentity.delete(label: label)
        exit(0)
      }
      return try DeviceIdentity.loadOrCreate(label: label, name: name)
    }
    #endif
    return try DeviceIdentity.loadOrCreate(name: name)
  }

  /// Hosts this device verified and viewers it let in, signed with this device's key in the vault. Where the vault
  /// can't open, for this run only: nobody gets in on the strength of something this device can't check.
  static let knownHosts: any TrustStore = VaultTrustRecords.store(scope: "hosts") ?? MemoryTrustStore()
  static let trustedViewers: any TrustStore = VaultTrustRecords.store(scope: "viewers") ?? MemoryTrustStore()

  /// The user's devices in the vault: another of them comes in with no code. Published the first time it's asked for.
  static let keys: VaultDeviceKeys? = {
    let keys = VaultDeviceKeys()
    keys?.publish()
    return keys
  }()
  #endif

  /// Runs `then`, first opening the window a device key that needs the user signs in if it has to: only for what the user
  /// just clicked. A no still runs it: the proof or the remembered approval is left out, and the other side asks for a code.
  @MainActor static func whileSigning(_ reason: String, then: @escaping @MainActor () -> Void) {
    #if !os(Linux) && !os(Windows) && !os(Android)
      guard VaultDeviceKeys.mustAskBeforeSigning else { return then() }
      Task { @MainActor in
        await VaultDeviceKeys.confirmPresence(reason: reason)
        then()
      }
    #else
      then()
    #endif
  }
}

/// One connection to a host, as the screens see it.
@Observable
public final class ViewerSession: Identifiable {
  public let id = UUID()
  public let host: DiscoveredHost
  public private(set) var state: RemoteViewer.State = .connecting
  public private(set) var stats = RemoteViewer.Stats()
  /// The windows the host lets this viewer pick (empty: it shares one thing), once asked.
  public private(set) var windows: [WindowInfo] = []
  /// Resolution, bitrate cap, frame rate and codec for this stream (automatic by default).
  public var settings = StreamSettings.automatic {
    didSet { if settings != oldValue { viewer?.setSettings(settings) } }
  }
  /// How the host puts this session's input into its window, once a host that lets viewers choose (a Mac sharing
  /// windows) said: in the background, or with its own pointer on the window brought forward (hover works).
  public private(set) var inputMode: InputMode?
  /// What the host lets this device do, once it said.
  public private(set) var grant: Grant?

  /// Asks for the other mode; `inputMode` follows the host's answer.
  public func setInputMode(_ mode: InputMode) { viewer?.setInputMode(mode) }

  /// Whether the stream is on screen: a hidden one (another tab in front) is paused on the host.
  public var isShown = true {
    didSet { if isShown != oldValue { sendViewport() } }
  }
  let presenter = FramePresenter()
  private var viewer: RemoteViewer?
  #if !os(Linux) && !os(Windows) && !os(Android)
  private var linkFinder: WiredLinkFinder?
  #endif
  private let window: UInt32
  /// The longest side of the screen the picture is on, in pixels, once its view said.
  private var screenDimension: Int?
  private var viewportTask: Task<Void, Never>?

  /// `window` asks the host for that window (0: what it shares).
  init(host: DiscoveredHost, window: UInt32 = 0) {
    self.host = host
    self.window = window
  }

  /// The stream's name: the window's title, or the host's name.
  public var title: String {
    if case .streaming(let info) = state, !info.title.isEmpty { return info.title }
    return host.name
  }

  public var isStreaming: Bool {
    if case .streaming = state { true } else { false }
  }

  /// Zoomed in (the host sends only what's on screen).
  public private(set) var isZoomed = false

  public func resetZoom() { presenter.resetZoom() }

  public func requestWindows() { viewer?.requestWindows() }

  /// The user compared the codes on a new host: the same, or not.
  public func confirmHost() { viewer?.confirmHost() }
  public func rejectHost() { viewer?.rejectHost() }

  /// The session stopped because the certificate at this endpoint isn't the pinned one.
  public var hostKeyChanged: Bool { viewer?.hostKeyChanged ?? false }

  /// The user knows why this host's identity changed: forget its pin and connect again, with a new code to compare.
  public func forgetHostAndReconnect() {
    viewer?.forgetHost()
    close()
    state = .connecting
    start()
  }

  /// Shows another of the host's windows in this stream.
  /// Asks the host to resize the window shown to this size in points (a host sharing a window in place does; the
  /// stream then follows with the window's new picture). Needs a grant with input.
  public func resizeWindow(width: Int, height: Int) {
    _ = viewer?.runJob("resize \(width)x\(height)pt")
  }

  public func selectWindow(_ id: UInt32) {
    presenter.resetZoom()
    viewer?.selectWindow(id)
  }

  #if DEBUG
  /// Debug runs without touching the screen: `RemoteZoom` = "x,y,width,height" starts zoomed in on that part,
  /// `RemoteSettings` = "resolution,bitrate,fps,codec" (0 or "auto" for automatic) sets the stream (defaults or
  /// environment variables).
  private func applyDebugLaunch() {
    func value(_ key: String) -> String? {
      UserDefaults.standard.string(forKey: key) ?? ProcessInfo.processInfo.environment[key]
    }
    if let zoom = value("RemoteZoom")?.split(separator: ",").compactMap({ Double($0) }), zoom.count == 4 {
      presenter.show(NormalizedRect(x: zoom[0], y: zoom[1], width: zoom[2], height: zoom[3]))
    }
    if let parts = value("RemoteSettings")?.split(separator: ",").map(String.init), parts.count == 4 {
      settings = StreamSettings(
        maxDimension: UInt16(parts[0]) ?? 0, maxBitrate: UInt32(parts[1]) ?? 0, fps: UInt8(parts[2]) ?? 0,
        codec: parts[3] == "hevc" ? .hevc : parts[3] == "h264" ? .h264 : nil)
    }
    // A run connected by `RemoteConnect` has nobody to compare a new host's code.
    if value("RemoteConnect") != nil { viewer?.acceptsNewHost = true }
  }
  #endif

  /// The part on screen goes to the host a moment after a zoom or pan settles; hidden sends nothing.
  private func sendViewport() {
    viewportTask?.cancel()
    let rect = isShown ? presenter.visible : .none
    viewportTask = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(rect.isEmpty || rect.isFull ? 0 : 150))
      guard !Task.isCancelled else { return }
      self?.viewer?.setViewport(rect)
    }
  }

  func start() {
    do {
      #if os(Android)
      let viewer = try NativeRemote.viewer(
        for: host, window: window, maxDimension: maxDimension, output: presenter.window)
      #elseif os(Linux) || os(Windows)
      let viewer = try NativeRemote.viewer(for: host, window: window, maxDimension: maxDimension)
      #else
      let identity = try Device.identity()
      let connection = QUICTransport.connect(to: host.endpoint, identity: identity)
      let viewer = RemoteViewer(
        deviceName: Device.name, connection: connection, trust: Device.knownHosts,
        hostKey: host.id, maxDimension: maxDimension, window: window)
      #endif
      let presenter = presenter
      viewer.onFrame = { presenter.present($0) }
      viewer.onStateChange = { [weak self] state in
        Task { @MainActor in
          self?.state = state
          if case .streaming(let info) = state {
            if let host = self?.host { RecentHosts.shared.note(host) }
            presenter.setSource(CGSize(width: Int(info.sourceWidth), height: Int(info.sourceHeight)))
          }
        }
      }
      viewer.onWindows = { [weak self] list in Task { @MainActor in self?.windows = list } }
      viewer.onInputMode = { [weak self] mode in Task { @MainActor in self?.inputMode = mode } }
      viewer.onGrant = { [weak self] grant in Task { @MainActor in self?.grant = grant } }
      presenter.onVisibleChange = { [weak self] rect in
        Task { @MainActor in
          self?.isZoomed = !rect.isFull
          self?.sendViewport()
        }
      }
      viewer.onStats = { [weak self] stats in Task { @MainActor in self?.stats = stats } }
      #if !os(Linux) && !os(Windows) && !os(Android)
      // Connected over Wi-Fi with a cable to the host: move to the cable (no loss, a fraction of the latency).
      // `RemoteStayOnLink` (Debug) keeps it where it is, to measure Wi-Fi.
      let stays = UserDefaults.standard.bool(forKey: "RemoteStayOnLink")
        || ProcessInfo.processInfo.environment["RemoteStayOnLink"] != nil
      // If the link fails (the cable unplugged), reach the host again the way this session first did.
      let endpoint = host.endpoint
      viewer.reconnect = { QUICTransport.connect(to: endpoint, identity: identity) }
      viewer.deviceKeys = Device.keys
      viewer.onLinks = { [weak self, weak viewer] links in
        guard !stays, !QUICTransport.usesWiredLink(connection) else { return }
        let finder = WiredLinkFinder(links: links, identity: identity) { [weak viewer] links in
          guard let viewer, !QUICTransport.usesWiredLink(viewer.currentLink) else { return links.forEach { $0.close() } }
          viewer.move(to: links)
        }
        Task { @MainActor in
          self?.linkFinder?.stop()
          self?.linkFinder = finder
          finder.start()
        }
      }
      #endif
      self.viewer = viewer
      #if DEBUG
      applyDebugLaunch()
      #endif
      viewer.start()
    } catch {
      #if os(Linux) || os(Windows) || os(Android)
      state = .closed(reason: "Can't reach \(host.name): \(error)")
      #else
      state = .closed(reason: "This device has no identity: \(error)")
      #endif
    }
  }

  func send(_ event: InputEvent) { viewer?.send(event) }

  public func close() {
    #if !os(Linux) && !os(Windows) && !os(Android)
    linkFinder?.stop()
    linkFinder = nil
    #endif
    viewer?.close()
    viewer = nil
  }

  /// The picture's view says which screen it is on (iPhone and iPad), when it first knows and when that changes: an
  /// iPhone Duo opened or closed, the window on an external display. `maxDimension` is its longest side in pixels.
  func setScreen(maxDimension: Int) {
    let dimension = min(maxDimension, 3840)
    screenDimension = dimension
    viewer?.setScreen(maxDimension: dimension)
  }

  /// The most worth streaming: the screen the picture is on once its view said (`setScreen`), the device's before.
  private var maxDimension: Int { screenDimension ?? Self.deviceMaxDimension }

  /// The longest side of this device's screen in pixels. On iPhone and iPad only a first guess for a session that
  /// connects before its picture is in a window: `UIScreen.main` is an iPhone Duo's outer screen whichever is lit.
  private static var deviceMaxDimension: Int {
    #if os(macOS)
    let size = NSScreen.main.map { $0.frame.size.applying(.init(scaleX: $0.backingScaleFactor, y: $0.backingScaleFactor)) }
    #elseif canImport(UIKit)
    let size = Optional(UIScreen.main.nativeBounds.size)
    #else
    let size: CGSize? = nil
    #endif
    return min(Int(max(size?.width ?? 2560, size?.height ?? 2560)), 3840)
  }
}

/// Hosts on the local network, plus any typed-in address.
@Observable
public final class HostDirectory {
  public private(set) var hosts: [DiscoveredHost] = []
  private let browser = HostBrowser()

  public init() {}

  public func start() {
    browser.start { [weak self] found in Task { @MainActor in self?.hosts = found } }
  }

  public func stop() { browser.stop() }
}

#if os(macOS)
/// Sharing this Mac.
@Observable
public final class HostController {
  public enum Source: String, CaseIterable, Identifiable {
    case display = "Display"
    case window = "One window"
    /// Viewers pick windows, each its own stream; a new one starts with the frontmost window.
    case anyWindow = "Any window"
    case testPattern = "Test pattern"
    /// A small app drawn in pixels with an animation and sounds, for trying the agent tools (remote-cli `shot`,
    /// `capture`) without permissions.
    case demo = "Demo app"
    public var id: String { rawValue }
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
  /// Move the shared window onto a display only Remote sees, so it keeps working while out of the user's way.
  public var usesVirtualDisplay = true
  /// A window shared in place also shows its app's menus, popovers and sheets over it (it has to be on screen).
  public var capturesMenus = false
  public private(set) var windows: [HostWindow] = []
  public private(set) var port: UInt16?
  /// The UDP port to listen on (Debug: another one lets a second host run beside the usual one).
  public var listenPort = HostController.defaultPort
  /// Debug builds can approve every viewer, for automated runs.
  public var approvesEveryone = false
  /// The test pattern at 2560×1600 with moving noise, so the stream runs at its bitrate cap (Debug, for link tests).
  public var stressPattern = false
  /// Advertise over Bonjour (off for runs against the simulator, which connects by address).
  public var advertises = true
  /// Accept connections from this Mac only.
  public var loopbackOnly = false
  /// The highest bitrate to stream at, bits per second (nil: the host's default).
  public var bitrate: Int?
  /// Send a smaller picture, for the viewer to upscale, when the bitrate is too low for a sharp full-size one.
  public var scalesResolution = true
  /// Shared windows: control them like a local mouse (focus the window, move this Mac's pointer), so hover works
  /// too; off (the default), input reaches the window in the background without disturbing whoever uses this Mac,
  /// web pages' clicks through Accessibility.
  public var controlsLikeLocalMouse = false
  /// A token agents (remote-cli `--token`) connect with instead of pairing, so a rebuilt CLI needs no approval.
  public var agentToken: String?
  /// Let approved viewers launch and quit apps, read their output and use the clipboard (remote-cli `launch`, …).
  public var hostTools = false

  private var host: RemoteHost?
  private var listener: QUICListener?
  /// Keeps App Nap from throttling capture and encoding while the window is in the background.
  private var activity: NSObjectProtocol?
  private let trust = Device.trustedViewers

  public init() {
    reloadTrusted()
  }

  public func reloadWindows() {
    windows = HostWindows.list()
    if let windowID, !windows.contains(where: { $0.id == windowID }) { self.windowID = nil }
  }

  public func start() {
    guard !isSharing else { return }
    error = nil
    do {
      let identity = try Device.identity()
      let useTestPattern = source == .testPattern || source == .demo
      if !useTestPattern, !DisplayInjector.isTrusted(prompt: true) {
        error = "Allow Remote in Privacy & Security › Accessibility so viewers can control this Mac."
      }
      let window = source == .window || source == .anyWindow ? windows.first(where: { $0.id == windowID }) : nil
      if source == .window, window == nil {
        error = "Choose a window to share."
        return
      }
      let inPlace: WindowCaptureSource.Placement = capturesMenus ? .inPlaceWithMenus : .inPlace
      let placement: WindowCaptureSource.Placement = usesVirtualDisplay ? .virtualDisplay : inPlace
      let source = source
      let stress = stressPattern
      let injector: any InputInjector =
        if useTestPattern {
          RecordingInjector()
        } else {
          {
            let mac = MacInputInjector()
            mac.controlsLikeLocalMouse = controlsLikeLocalMouse
            return mac
          }()
        }
      let host = RemoteHost(
        configuration: {
          var configuration = RemoteHost.Configuration(deviceName: Device.name)
          if let bitrate { configuration.bitrate = bitrate }
          configuration.scalesResolution = scalesResolution
          configuration.agentToken = agentToken
          configuration.hostTools = hostTools
          return configuration
        }(),
        trust: trust, injector: injector,
        makeSource: {
          switch source {
          case .testPattern: stress ? SyntheticSource(width: 2560, height: 1600, noise: true) : SyntheticSource()
          case .demo: DemoSource()
          case .display: ScreenCaptureSource()
          case .window: WindowCaptureSource(window: window!, placement: placement)
          case .anyWindow:
            // A new stream shows the chosen window (Debug: `-RemoteWindow`), or the frontmost, until the viewer picks
            // another.
            if let chosen = window ?? HostWindows.list().first(where: \.isOnScreen) {
              WindowCaptureSource(window: chosen, placement: inPlace)
            } else {
              SyntheticSource()
            }
          }
        })
      host.deviceKeys = Device.keys
      host.isAttended = { MacAttendance.someoneIsHere }
      if source == .anyWindow {
        // In place: a private display holds one window at a time (FB17797423), and each stream is one window.
        host.windowSources = .init(
          list: {
            HostWindows.list().filter { !$0.title.isEmpty }.map {
              WindowInfo(
                id: $0.id, app: $0.appName, title: $0.title, width: UInt16(clamping: Int($0.frame.width)),
                height: UInt16(clamping: Int($0.frame.height)))
            }
          },
          make: { id in
            HostWindows.list().first { $0.id == id }.map { WindowCaptureSource(window: $0, placement: inPlace) }
          })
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
      let listener = QUICListener(
        identity: identity, serviceName: advertises ? Device.name : nil, port: listenPort,
        loopbackOnly: loopbackOnly)
      if !loopbackOnly {
        let port = listenPort
        host.links = { HostLinks(port: port, addresses: WiredLinks.localAddresses()) }
      }
      try listener.start { connection in host.accept(connection) }
      self.host = host
      self.listener = listener
      port = listenPort
      isSharing = true
      activity = ProcessInfo.processInfo.beginActivity(
        options: [.userInitiated, .latencyCritical], reason: "Sharing this Mac's screen")
    } catch {
      self.error = "Couldn't start sharing: \(error.localizedDescription)"
    }
  }

  public func stop() {
    host?.disconnect()
    listener?.stop()
    host = nil
    listener = nil
    if let activity { ProcessInfo.processInfo.endActivity(activity) }
    activity = nil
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

/// Open sessions, so a window or a cover can find its session by id.
@Observable
public final class SessionStore {
  private var sessions: [UUID: ViewerSession] = [:]
  /// The order they were opened in.
  private var order: [UUID] = []

  public init() {}

  /// The open sessions, oldest first: connecting, streaming, or closed with their window still up.
  public var all: [ViewerSession] { order.compactMap { sessions[$0] } }

  /// Starts connecting to `host`; `window` asks for that window as its own stream.
  public func open(_ host: DiscoveredHost, window: UInt32 = 0) -> ViewerSession {
    let session = ViewerSession(host: host, window: window)
    sessions[session.id] = session
    order.append(session.id)
    Device.whileSigning("show \(host.name) this is your device") { session.start() }
    return session
  }

  public func session(_ id: UUID) -> ViewerSession? { sessions[id] }

  public func close(_ id: UUID) {
    order.removeAll { $0 == id }
    sessions.removeValue(forKey: id)?.close()
  }
}
