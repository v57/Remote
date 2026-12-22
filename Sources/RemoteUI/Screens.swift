import ComponentKit
import RemoteCore
import RemoteKit
import RemoteTransport
import SwiftUI

/// The live session: the picture with input, the state over it until frames arrive, and the stream's controls:
/// fit after zooming in, the stream's settings, and the host's windows.
public struct SessionView: View {
  let session: ViewerSession
  let onClose: (() -> Void)?
  let openWindow: ((WindowInfo) -> Void)?
  /// `-RemoteShowStats YES` (or the environment variable) opens with the stats shown, for debugging.
  @State private var showsStats =
    UserDefaults.standard.bool(forKey: "RemoteShowStats") || ProcessInfo.processInfo.environment["RemoteShowStats"] != nil
  @State private var showsKeyboard = false
  @State private var showsSettings = false
  @State private var showsWindows = false
  /// What fingers do (iPhone and iPad), kept between sessions; in touch mode, whether taps use the right button.
  @AppStorage("RemoteTouchMode") private var touchMode = TouchMode.touch
  @State private var usesRightButton = false

  /// `onClose` adds a close button (iPhone, iPad and Android, where the session covers the screen); `openWindow` opens one of
  /// the host's windows as its own stream (a tab, or a window on the Mac).
  public init(session: ViewerSession, onClose: (() -> Void)? = nil, openWindow: ((WindowInfo) -> Void)? = nil) {
    self.session = session
    self.onClose = onClose
    self.openWindow = openWindow
  }

  public var body: some View {
    ZStack {
      RemoteVideoView(
        presenter: session.presenter, send: { session.send($0) }, showsKeyboard: showsKeyboard, touchMode: touchMode,
        usesRightButton: usesRightButton, keyboardHidden: { showsKeyboard = false },
        screenChanged: { session.setScreen(maxDimension: $0) }
      )
      .ignoresSafeArea()
      if case .streaming(let info) = session.state {
        if showsStats {
          StatsBadge(stats: session.stats, info: info, presenter: session.presenter)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            .padding(KitMetrics.gutter)
        }
      } else {
        SessionStatus(session: session)
      }
    }
    #if os(macOS) || os(Linux) || os(Windows)
    // The kit's title and tools in the system toolbar: the kit's own bar would run the picture up under it and fade
    // the window's ground over the black video.
    .toolbar {
      KitToolbarItem(placement: .navigation) {
        KitTitle(session.title, meta: titleMeta, systemImage: "display", status: status).padding(.leading, 6)
      }
      KitToolbarTitleSpace()
      KitToolbarItem {
        ToolGroup(iconOnly: true) { controls }
      }
    }
    .kitHidesSystemTitle()
    #else
    .overlay(alignment: .topLeading) {
      HStack(spacing: KitMetrics.gutter) {
        ToolGroup(iconOnly: true) {
          if let onClose { Button("Close", systemImage: "xmark", action: onClose) }
          Button("Keyboard", systemImage: "keyboard") { showsKeyboard.toggle() }.kitToolOn(showsKeyboard)
        }
        ToolGroup { touchControls }
        ToolGroup(iconOnly: true) { controls }
      }
      .padding(KitMetrics.gutter)
    }
    #endif
    .background(Color.black)
    .kitSheet(isPresented: $showsSettings) { StreamSettingsSheet(session: session) { showsSettings = false } }
    .kitSheet(isPresented: $showsWindows) {
      WindowsSheet(session: session, openWindow: openWindow) { showsWindows = false }
    }
  }

  /// The title's status line: the host, when the stream is named after one of its windows.
  private var titleMeta: [String] {
    (session.title == session.host.name ? [] : [session.host.name]) + (session.grant?.input == false ? ["View only"] : [])
  }

  /// The title's live icon: working until the stream starts, failed once it closed.
  private var status: WorkStatus {
    switch session.state {
    case .connecting, .pairing, .waitingForStream: .working
    case .streaming: .idle
    case .closed(let reason): .failed(reason)
    }
  }

  /// Touch or trackpad, and in touch mode which button a tap presses (the right one while on).
  @ViewBuilder private var touchControls: some View {
    Button(
      touchMode == .touch ? "Touch" : "Trackpad",
      systemImage: touchMode == .touch ? "hand.point.up.left" : "rectangle.and.hand.point.up.left"
    ) {
      touchMode = touchMode == .touch ? .trackpad : .touch
    }
    .kitHelp("Touch: tap where you click. Trackpad: move a cursor as on a Mac trackpad.")
    if touchMode == .touch {
      Button(
        usesRightButton ? "Right click" : "Left click",
        systemImage: usesRightButton ? "computermouse.fill" : "computermouse"
      ) { usesRightButton.toggle() }
      .kitToolOn(usesRightButton)
    }
  }

  @ViewBuilder private var controls: some View {
    if session.isZoomed {
      Button("Fit", systemImage: "arrow.down.right.and.arrow.up.left") { session.resetZoom() }
        .kitHelp("Show all of it")
    }
    Button("Windows", systemImage: "macwindow.on.rectangle") { showsWindows = true }
      .kitHelp("The host's windows")
    Button("Stream", systemImage: "slider.horizontal.3") { showsSettings = true }
      .kitHelp("Resolution, bitrate, frame rate and codec")
    Button("Stats", systemImage: "gauge.with.dots.needle.33percent") { showsStats.toggle() }
      .kitToolOn(showsStats)
  }
}

/// The stream's settings, applied as they change: automatic lets the host adapt.
struct StreamSettingsSheet: View {
  @Bindable var session: ViewerSession
  let done: () -> Void

  var body: some View {
    KitSheet(
      title: "Stream", meta: "Automatic lets the host adapt to the network. Zooming in sends only what's on screen.",
      systemImage: "slider.horizontal.3"
    ) {
      FormCard {
        FormRow("Resolution", help: "The longest side", systemImage: "aspectratio", hue: .indigo) {
          KitPicker(
            selection: $session.settings.maxDimension,
            options: [("Automatic", 0), ("1280", 1280), ("1920", 1920), ("2560", 2560), ("3840", 3840)])
        }
        FormRow("Bitrate", help: "The most it may use", systemImage: "speedometer", hue: .orange) {
          KitPicker(
            selection: $session.settings.maxBitrate,
            options: [
              ("Automatic", 0), ("5 Mbps", 5_000_000), ("10 Mbps", 10_000_000), ("20 Mbps", 20_000_000),
              ("40 Mbps", 40_000_000), ("80 Mbps", 80_000_000),
            ])
        }
        FormRow("Frame rate", systemImage: "film.stack", hue: .green) {
          KitPicker(
            selection: $session.settings.fps, options: [("Automatic", 0), ("30 fps", 30), ("60 fps", 60), ("120 fps", 120)])
        }
        FormRow("Codec", systemImage: "cpu", hue: .gray) {
          KitPicker(
            selection: $session.settings.codec,
            options: [("Automatic", nil), ("HEVC", VideoCodec.hevc), ("H.264", VideoCodec.h264)])
        }
      }
      if let mode = session.inputMode {
        FormCard(
          footer: mode == .localMouse
            ? "The window comes forward and the host's pointer moves, so hover and tooltips work. Whoever is at it sees this."
            : "Input goes to the window's app alone, so whoever is at the host keeps working. Hover doesn't reach it."
        ) {
          FormRow("Input", systemImage: "cursorarrow.motionlines", hue: .purple) {
            KitPicker(
              selection: Binding(get: { mode }, set: { session.setInputMode($0) }),
              options: [("Background", InputMode.background), ("Host's pointer", InputMode.localMouse)])
          }
        }
      }
    } footer: {
      Button("Automatic") { session.settings = .automatic }
      Button("Done", action: done).buttonStyle(.kitPrimary).keyboardShortcut(.defaultAction)
    }
  }
}

/// The host's windows, when it lets viewers pick: show one in this stream, or open it as another stream.
struct WindowsSheet: View {
  let session: ViewerSession
  let openWindow: ((WindowInfo) -> Void)?
  let done: () -> Void

  var body: some View {
    KitSheet(title: "Windows", meta: "On \(session.host.name)", systemImage: "macwindow.on.rectangle") {
      if session.windows.isEmpty {
        FormCard(footer: "To pick windows here, choose Any window as the source on the host.") {
          FormRow("This host shares one thing", systemImage: "display", hue: .gray) { EmptyView() }
        }
      } else {
        FormCard {
          ForEach(session.windows) { window in
            FormRow(window.title.isEmpty ? window.app : window.title, help: window.app, systemImage: "macwindow", hue: .blue) {
              HStack(spacing: 6) {
                Button("Show") {
                  session.selectWindow(window.id)
                  done()
                }
                .buttonStyle(.kit)
                if let openWindow {
                  Button("Open", systemImage: "plus.rectangle.on.rectangle") {
                    openWindow(window)
                    done()
                  }
                  .buttonStyle(.kit)
                }
              }
            }
          }
        }
      }
    } footer: {
      Button("Done", action: done).buttonStyle(.kitPrimary).keyboardShortcut(.defaultAction)
    }
    .onAppear { session.requestWindows() }
  }
}

/// A session's picture with input and nothing around it: no toolbar, no sheets, no ground of its own. For another
/// app's pane (Code's preview shows a window of another device in it); until frames arrive the state shows over it
/// as in `SessionView`, with the pairing code's buttons. Size it to the stream's proportions (`ViewerSession.state`'s
/// `StreamInfo`).
///
/// ```swift
/// let session = sessions.open(.address("studio-pc.local", port: 47990))
/// SessionPicture(session: session)
/// ```
public struct SessionPicture: View {
  let session: ViewerSession

  public init(session: ViewerSession) {
    self.session = session
  }

  public var body: some View {
    ZStack {
      RemoteVideoView(
        presenter: session.presenter, send: { session.send($0) },
        screenChanged: { session.setScreen(maxDimension: $0) })
      if case .streaming = session.state {
      } else {
        SessionStatus(session: session)
      }
    }
  }
}

/// The session's state until frames arrive, on a card over the picture: connecting, the pairing code to compare,
/// starting, or why it closed.
struct SessionStatus: View {
  let session: ViewerSession

  var body: some View {
    let hostName = session.host.name
    Group {
      switch session.state {
      case .connecting:
        EmptyState(systemImage: "display", title: "Connecting to \(hostName)…", status: .working)
      case .pairing(let code, hostVerified: false):
        EmptyState(
          systemImage: "checkmark.shield", title: "Is this \(hostName)?",
          message: "This device hasn't connected to it before. Check that it shows the same code."
        ) {
          KitSafetyCode(code, groupSize: 3, columns: 2)
        } actions: {
          Button("Doesn't Match", role: .destructive) { session.rejectHost() }.buttonStyle(.kit)
          Button("Same Code") { session.confirmHost() }.buttonStyle(.kitPrimary)
        }
      case .pairing(let code, hostVerified: true):
        EmptyState(
          systemImage: "checkmark.shield", title: "Approve this device on \(hostName)",
          message: "Check that it shows the same code.", status: .working
        ) {
          KitSafetyCode(code, groupSize: 3, columns: 2)
        } actions: {}
      case .waitingForStream, .streaming:
        EmptyState(systemImage: "display", title: "Starting the stream…", status: .working)
      case .closed(let reason):
        if session.hostKeyChanged {
          EmptyState(
            systemImage: "exclamationmark.shield", title: "\(hostName) isn't the device you connected to before",
            message: reason.map { "\($0)" }
          ) {
            EmptyView()
          } actions: {
            Button("Forget This Host and Connect", role: .destructive) { session.forgetHostAndReconnect() }
              .buttonStyle(.kit)
          }
        } else {
          EmptyState(
            systemImage: "display", title: "Disconnected", message: reason.map { "\($0)" }, status: .failed(reason))
        }
      }
    }
    .fixedSize(horizontal: false, vertical: true)
    .frame(maxWidth: 360)
    .kitSurface(.card)
  }
}

/// The stream's figures, over the picture's corner (Stats).
struct StatsBadge: View {
  let stats: RemoteViewer.Stats
  let info: StreamInfo
  let presenter: FramePresenter

  var body: some View {
    KitStatusPill {
      VStack(alignment: .trailing, spacing: 2) {
        Text("\(stats.framesPerSecond) fps")
        Text("\(info.width)×\(info.height) \(presenter.upscales ? "MetalFX" : presenter.renderer.rawValue)")
        Text(String(format: "%.1f Mbps", Double(stats.bitsPerSecond) / 1_000_000))
        if let rtt = stats.roundTrip { Text(String(format: "%.1f ms", rtt)) }
        if stats.lossRate > 0 { Text(String(format: "%.1f%% loss", stats.lossRate * 100)) }
        if stats.repairedFrames > 0 { Text("\(stats.repairedFrames) repaired") }
        if stats.resentFrames > 0 { Text("\(stats.resentFrames) resent") }
        if stats.lostFrames > 0 { Text("\(stats.lostFrames) lost") }
      }
      .kitFont(.caption)
      .monospacedDigit()
    }
    .environment(\.colorScheme, .dark)
  }
}

/// Hosts to connect to: the ones Bonjour finds, or an address.
public struct HostList: View {
  @State private var directory = HostDirectory()
  @State private var address = ""
  private var recents: RecentHosts { .shared }
  let connect: (DiscoveredHost) -> Void

  public init(connect: @escaping (DiscoveredHost) -> Void) {
    self.connect = connect
  }

  public var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      // The hosts last streamed from, hidden until there is one.
      if !recents.entries.isEmpty {
        FormCard("Recent") {
          ForEach(recents.entries) { entry in recentRow(entry, isMostRecent: entry.id == recents.entries.first?.id) }
        }
      }
      FormCard("Connect to", footer: directory.hosts.isEmpty ? Self.emptyFooter : nil) {
        ForEach(directory.hosts) { host in
          FormRow("\(host.name)", help: "On this network", systemImage: "desktopcomputer", hue: .blue) {
            Button("Connect") { connect(host) }.buttonStyle(.kitPrimary)
          }
        }
        FormRow(
          "Address", help: Self.addressHelp, systemImage: "network", hue: .gray,
          field: TextField("192.168.1.20:\(String(47990))", text: $address).onSubmit(connectToAddress))
      }
      if !address.isEmpty {
        Button("Connect to \(address)", action: connectToAddress).buttonStyle(.kit)
      }
    }
    .onAppear { directory.start() }
    .onDisappear { directory.stop() }
  }

  #if os(Windows)
  // No DNS-SD browser here yet: hosts are typed in.
  private static var emptyFooter: LocalizedStringKey {
    "Type the address of a Mac, PC or Linux desktop sharing its screen."
  }
  private static var addressHelp: LocalizedStringKey { "host:port" }
  #elseif os(Linux) || os(Android)
  private static var emptyFooter: LocalizedStringKey { "Computers sharing their screen on this network show up here." }
  private static var addressHelp: LocalizedStringKey { "host:port, for a host Bonjour can't see" }
  #else
  private static var emptyFooter: LocalizedStringKey { "Macs sharing their screen on this network show up here." }
  private static var addressHelp: LocalizedStringKey { "host:port, for a host Bonjour can't see" }
  #endif

  /// A recent host: whether it is on the network now (what the directory found, nothing is asked of the host) and
  /// when it last streamed. It connects as a found host does; the last one says Reconnect. One that was found on the
  /// network and isn't there now has no button: only its address would reach it.
  @ViewBuilder private func recentRow(_ entry: RecentHosts.Entry, isMostRecent: Bool) -> some View {
    let found = directory.hosts.first { $0.id == entry.id }
    let target = found ?? entry.port.map { DiscoveredHost.address(entry.name, port: $0) }
    let when = entry.lastConnected.formatted(.relative(presentation: .named))
    let help =
      if entry.port != nil, found == nil {
        String(localized: "Address · connected \(when)")
      } else if found != nil {
        String(localized: "On this network · connected \(when)")
      } else {
        String(localized: "Not on this network · connected \(when)")
      }
    FormRow(entry.name, help: help, systemImage: entry.port == nil ? "desktopcomputer" : "network", hue: .gray) {
      if let target {
        if isMostRecent {
          Button("Reconnect") { connect(target) }.buttonStyle(.kitPrimary)
        } else {
          Button("Connect") { connect(target) }.buttonStyle(.kit)
        }
      }
    }
    .titleAccessory {
      // An address isn't looked for, so it has no dot.
      if entry.port == nil || found != nil { StatusDot(hue: found != nil ? .green : .gray, isHollow: found == nil) }
    }
  }

  private func connectToAddress() {
    let parts = address.split(separator: ":")
    guard let host = parts.first else { return }
    let port = parts.count > 1 ? UInt16(parts[1]) ?? 47_990 : 47_990
    connect(.address(String(host), port: port))
  }
}

/// The sessions open now, as a card over the host list: each stream's title, with what it is doing (connecting,
/// comparing codes, streaming at its size, or why it closed). Nothing while there are none.
public struct SessionList: View {
  let sessions: SessionStore

  public init(sessions: SessionStore) {
    self.sessions = sessions
  }

  public var body: some View {
    if !sessions.all.isEmpty {
      FormCard("Sessions") {
        ForEach(sessions.all) { session in
          FormRow(
            session.title, help: Self.detail(session), systemImage: "display", hue: .blue, status: Self.status(session)
          ) { EmptyView() }
        }
      }
    }
  }

  private static func status(_ session: ViewerSession) -> WorkStatus {
    switch session.state {
    case .connecting, .pairing, .waitingForStream: .working()
    case .streaming: .idle
    case .closed(let reason): .failed(reason)
    }
  }

  private static func detail(_ session: ViewerSession) -> String {
    // A window's stream is titled by the window: say whose it is.
    let host = session.title == session.host.name ? [] : [session.host.name]
    let state =
      switch session.state {
      case .connecting: String(localized: "Connecting…")
      case .pairing: String(localized: "Comparing codes")
      case .waitingForStream: String(localized: "Starting the stream…")
      case .streaming(let info):
        session.grant?.input == false
          ? String(localized: "Streaming \(info.width)×\(info.height), view only")
          : String(localized: "Streaming \(info.width)×\(info.height)")
      case .closed(let reason): reason ?? String(localized: "Disconnected")
      }
    return (host + [state]).joined(separator: " · ")
  }
}

#if os(macOS) || os(Linux) || os(Windows)
/// Sharing this Mac (or this Linux or Windows desktop): on and off, what's shared, who may connect.
public struct HostPanel: View {
  @Bindable var controller: HostController
  /// What the device asking now gets if the user allows it.
  @State private var access = Grant.fullControl

  public init(controller: HostController) {
    self.controller = controller
  }

  public var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      FormCard(Self.thisDevice, footer: controller.error) {
        FormRow("Share \(Self.thisDeviceInSentence)", help: statusText, systemImage: "rectangle.on.rectangle", hue: .green) {
          Toggle("Share \(Self.thisDeviceInSentence)", isOn: Binding(get: { controller.isSharing }, set: { $0 ? controller.start() : controller.stop() }))
            .labelsHidden()
            .toggleStyle(.kitSwitch)
        }
        FormRow("Source", help: "What viewers see", systemImage: "display", hue: .indigo) {
          KitPicker(
            "Source", selection: $controller.source, options: HostController.Source.allCases.map { ($0.title, $0) }
          )
          .disabled(controller.isSharing)
        }
        if controller.source == .window || controller.source == .anyWindow {
          FormRow(
            "Window",
            help: controller.source == .window
              ? "Only this window is shared and controlled" : "The first stream's window; viewers pick others",
            systemImage: "macwindow", hue: .orange
          ) {
            KitPicker(
              "Window", selection: $controller.windowID,
              options: windowOptions
            )
            .kitPickerMaxWidth(240)
            .disabled(controller.isSharing)
          }
          #if os(macOS)
          FormRow(
            "Control like a local mouse",
            help: "Focuses the window and moves this Mac's pointer, so hover works too; off, input reaches it in the background",
            systemImage: "cursorarrow.click", hue: .blue
          ) {
            Toggle("Control like a local mouse", isOn: $controller.controlsLikeLocalMouse)
              .labelsHidden()
              .toggleStyle(.kitSwitch)
              .disabled(controller.isSharing)
          }
          if controller.source == .window {
            FormRow(
              "Keep out of the way",
              help: "Moves the window to a display only Remote sees, with its menus and dialogs; it comes back when sharing stops",
              systemImage: "rectangle.dashed", hue: .gray
            ) {
              Toggle("Keep out of the way", isOn: $controller.usesVirtualDisplay)
                .labelsHidden()
                .toggleStyle(.kitSwitch)
                .disabled(controller.isSharing)
            }
          }
          if controller.source == .anyWindow || (controller.source == .window && !controller.usesVirtualDisplay) {
            FormRow(
              "Show its menus",
              help: "Adds the app's menus, popovers and sheets over the window to the picture; the window has to be on screen",
              systemImage: "filemenu.and.selection", hue: .gray
            ) {
              Toggle("Show its menus", isOn: $controller.capturesMenus)
                .labelsHidden()
                .toggleStyle(.kitSwitch)
                .disabled(controller.isSharing)
            }
          }
          #endif
        }
      }
      .onChange(of: controller.source) {
        if controller.source == .window || controller.source == .anyWindow { controller.reloadWindows() }
      }
      if !controller.trustedViewers.isEmpty {
        FormCard("Approved devices", footer: "They connect without asking again.") {
          ForEach(controller.trustedViewers, id: \.fingerprint) { viewer in
            FormRow(viewer.name, help: String(viewer.fingerprint.prefix(16)), systemImage: "ipad", hue: .gray) {
              HStack {
                KitPicker(
                  selection: Binding(
                    get: { viewer.grant },
                    set: { controller.setGrant($0, for: viewer.fingerprint) }),
                  options: Self.accessOptions)
                Button("Remove", role: .destructive) { controller.revoke(viewer.fingerprint) }.buttonStyle(.kit)
              }
            }
          }
        }
      }
    }
    .kitDialog(
      "Allow \(shown?.deviceName ?? String(localized: "this device")) to connect to \(Self.thisDeviceInSentence)?",
      isPresented: Binding(
        get: { shown != nil },
        set: { if !$0, let shown { controller.pairing.answer(shown.id, grant: nil) } }),
      message: "Check that it shows the same code.", systemImage: "checkmark.shield", confirm: "Allow"
    ) {
      VStack(spacing: KitMetrics.gutter) {
        KitSafetyCode(shown?.code ?? "", groupSize: 3, columns: 2)
        KitPicker(selection: $access, options: Self.accessOptions)
      }
    } action: {
      // The request this dialog showed; another that came in meanwhile waits for its own.
      if let shown { controller.pairing.answer(shown.id, grant: access) }
    }
    .onChange(of: shown?.id) { access = .fullControl }
  }

  private var shown: RemoteHost.PairingRequest? { controller.pairing.shown }

  private static let accessOptions: [(LocalizedStringKey, Grant)] = [("Full control", .fullControl), ("View only", .viewOnly)]

  #if os(macOS)
  private static var thisDevice: String { String(localized: "This Mac") }
  private static var thisDeviceInSentence: String { String(localized: "this Mac") }
  #else
  private static var thisDevice: String { String(localized: "This computer") }
  private static var thisDeviceInSentence: String { String(localized: "this computer") }
  #endif

  private var windowOptions: [(LocalizedStringKey, UInt32?)] {
    [(controller.source == .window ? "Choose…" : "The frontmost", nil)]
      + controller.windows.map { ("\($0.displayName)", Optional($0.id)) }
  }

  private var statusText: LocalizedStringKey {
    switch controller.state {
    case .idle: controller.isSharing ? "Waiting for a viewer on port \(String(controller.port ?? 0))" : "Off"
    case .pairing(let viewer, _): "\(viewer) wants to connect"
    case .streaming(let viewer, let info):
      "\(viewer) is watching · \(info.width)×\(info.height) \(String(describing: info.codec))"
    }
  }
}

extension HostController.Source {
  /// The source's name in the picker, a key (its raw value is also an id).
  fileprivate var title: LocalizedStringKey {
    switch self {
    case .display: "Display"
    case .window: "One window"
    case .anyWindow: "Any window"
    case .testPattern: "Test pattern"
    case .demo: "Demo app"
    }
  }
}
#endif
