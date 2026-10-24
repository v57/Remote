import ComponentKit
import RemoteCore
import RemoteKit
import RemoteTransport
import SwiftUI

/// The live session: the picture with input, and the state over it until frames arrive.
public struct SessionView: View {
  let session: ViewerSession
  let onClose: (() -> Void)?
  /// `-RemoteShowStats YES` (or the environment variable) opens with the stats shown, for debugging.
  @State private var showsStats =
    UserDefaults.standard.bool(forKey: "RemoteShowStats") || ProcessInfo.processInfo.environment["RemoteShowStats"] != nil
  @State private var showsKeyboard = false

  /// `onClose` adds a close button (iPhone and iPad, where the session covers the screen).
  public init(session: ViewerSession, onClose: (() -> Void)? = nil) {
    self.session = session
    self.onClose = onClose
  }

  public var body: some View {
    ZStack {
      RemoteVideoView(presenter: session.presenter, send: { session.send($0) }, showsKeyboard: showsKeyboard)
        .ignoresSafeArea()
      if case .streaming(let info) = session.state {
        if showsStats {
          StatsBadge(stats: session.stats, info: info, presenter: session.presenter).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).padding(8)
        }
      } else {
        SessionStatus(state: session.state, hostName: session.host.name)
      }
    }
    .overlay(alignment: .topLeading) {
      if let onClose {
        HStack(spacing: 8) {
          Button("Close", systemImage: "xmark", action: onClose).labelStyle(.iconOnly).buttonStyle(.kit)
          Button("Keyboard", systemImage: "keyboard") { showsKeyboard.toggle() }
            .labelStyle(.iconOnly).buttonStyle(.kit)
          Button("Stats", systemImage: "gauge.with.dots.needle.33percent") { showsStats.toggle() }
            .labelStyle(.iconOnly).buttonStyle(.kit)
        }
        .padding(8)
      }
    }
    .background(Color.black)
  }
}

struct SessionStatus: View {
  let state: RemoteViewer.State
  let hostName: String

  var body: some View {
    VStack(spacing: 16) {
      switch state {
      case .connecting:
        LiveIcon(systemImage: "display", status: .working, size: 48)
        Text("Connecting to \(hostName)…").kitFont(.headline)
      case .pairing(let code):
        LiveIcon(systemImage: "checkmark.shield", status: .working, size: 48)
        Text("Approve this device on \(hostName)").kitFont(.headline)
        Text("Check that it shows the same code.").kitFont(.caption)
        PairingCodeView(code: code)
      case .waitingForStream, .streaming:
        LiveIcon(systemImage: "display", status: .working, size: 48)
        Text("Starting the stream…").kitFont(.headline)
      case .closed(let reason):
        LiveIcon(systemImage: "display", status: .failed(reason), size: 48)
        Text("Disconnected").kitFont(.headline)
        if let reason { Text(reason).kitFont(.caption).multilineTextAlignment(.center) }
      }
    }
    .padding(24)
    .frame(maxWidth: 360)
    .kitSurface(.card)
  }
}

/// The six-digit pairing code as two groups of three (KitSafetyCode groups by five).
struct PairingCodeView: View {
  let code: String

  var body: some View {
    let digits = Array(code.filter { $0.isASCII && $0.isNumber })
    KitSafetyCode(groups: stride(from: 0, to: digits.count, by: 3).map { String(digits[$0..<min($0 + 3, digits.count)]) })
  }
}

struct StatsBadge: View {
  let stats: RemoteViewer.Stats
  let info: StreamInfo
  let presenter: FramePresenter

  var body: some View {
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
    .padding(8)
    .kitSurface(.card)
  }
}

/// Hosts to connect to: the ones Bonjour finds, or an address.
public struct HostList: View {
  @State private var directory = HostDirectory()
  @State private var address = ""
  let connect: (DiscoveredHost) -> Void

  public init(connect: @escaping (DiscoveredHost) -> Void) {
    self.connect = connect
  }

  public var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      FormCard("Connect to", footer: directory.hosts.isEmpty ? "Macs sharing their screen on this network show up here." : nil) {
        ForEach(directory.hosts) { host in
          FormRow(host.name, help: "On this network", systemImage: "desktopcomputer", hue: .blue) {
            Button("Connect") { connect(host) }.buttonStyle(.kitPrimary)
          }
        }
        FormRow(
          "Address", help: "host:port, for a host Bonjour can't see", systemImage: "network", hue: .gray,
          field: TextField("192.168.1.20:\(String(47990))", text: $address).onSubmit(connectToAddress))
      }
      if !address.isEmpty {
        Button("Connect to \(address)", action: connectToAddress).buttonStyle(.kit)
      }
    }
    .onAppear { directory.start() }
    .onDisappear { directory.stop() }
  }

  private func connectToAddress() {
    let parts = address.split(separator: ":")
    guard let host = parts.first else { return }
    let port = parts.count > 1 ? UInt16(parts[1]) ?? 47_990 : 47_990
    connect(.address(String(host), port: port))
  }
}

#if os(macOS)
/// Sharing this Mac: on and off, what's shared, who may connect.
public struct HostPanel: View {
  @Bindable var controller: HostController

  public init(controller: HostController) {
    self.controller = controller
  }

  public var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      FormCard("This Mac", footer: controller.error) {
        FormRow("Share this Mac", help: statusText, systemImage: "rectangle.on.rectangle", hue: .green) {
          Toggle("Share this Mac", isOn: Binding(get: { controller.isSharing }, set: { $0 ? controller.start() : controller.stop() }))
            .labelsHidden()
            .toggleStyle(.kitSwitch)
        }
        FormRow("Source", help: "What viewers see", systemImage: "display", hue: .indigo) {
          Picker("Source", selection: $controller.source) {
            ForEach(HostController.Source.allCases) { Text($0.rawValue).tag($0) }
          }
          .labelsHidden()
          .fixedSize()
          .disabled(controller.isSharing)
        }
        if controller.source == .window {
          FormRow("Window", help: "Only this window is shared and controlled", systemImage: "macwindow", hue: .orange) {
            Picker("Window", selection: $controller.windowID) {
              Text("Choose…").tag(UInt32?.none)
              ForEach(controller.windows) { Text($0.displayName).lineLimit(1).tag(Optional($0.id)) }
            }
            .labelsHidden()
            .frame(maxWidth: 220)
            .disabled(controller.isSharing)
          }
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
      }
      .onChange(of: controller.source) { if controller.source == .window { controller.reloadWindows() } }
      if !controller.trustedViewers.isEmpty {
        FormCard("Approved devices", footer: "They connect without asking again.") {
          ForEach(controller.trustedViewers, id: \.fingerprint) { viewer in
            FormRow(viewer.name, help: String(viewer.fingerprint.prefix(16)), systemImage: "ipad", hue: .gray) {
              Button("Remove", role: .destructive) { controller.revoke(viewer.fingerprint) }.buttonStyle(.kit)
            }
          }
        }
      }
    }
    .kitDialog(
      "Allow \(controller.pendingRequest?.deviceName ?? "this device") to control this Mac?",
      isPresented: Binding(
        get: { controller.pendingRequest != nil },
        set: { if !$0 { controller.pendingRequest?.deny(); controller.pendingRequest = nil } }),
      message: "Check that it shows the same code.", systemImage: "checkmark.shield", confirm: "Allow"
    ) {
      PairingCodeView(code: controller.pendingRequest?.code ?? "")
    } action: {
      controller.pendingRequest?.approve()
      controller.pendingRequest = nil
    }
  }

  private var statusText: String {
    switch controller.state {
    case .idle: controller.isSharing ? "Waiting for a viewer on port \(controller.port ?? 0)" : "Off"
    case .pairing(let viewer, _): "\(viewer) wants to connect"
    case .streaming(let viewer, let info): "\(viewer) is watching · \(info.width)×\(info.height) \(info.codec)"
    }
  }
}
#endif
