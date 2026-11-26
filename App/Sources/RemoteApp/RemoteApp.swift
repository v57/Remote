import ComponentKit
import RemoteUI
import SwiftUI

/// The Mac app (host and viewer), and the Linux and Windows apps: its entry point is
/// App/Sources/Remote/RemoteMain.swift.
public struct RemoteApp: App {
  @State private var host = HostController()
  @State private var sessions = SessionStore()

  public init() {}

  public var body: some Scene {
    WindowGroup("Remote") {
      HomeView(host: host, sessions: sessions)
        .componentKit()
    }
    .windowResizability(.contentMinSize)

    WindowGroup("Session", id: "session", for: UUID.self) { $id in
      if let id, let session = sessions.session(id) {
        SessionWindow(session: session, sessions: sessions)
          .componentKit()
          .frame(minWidth: 480, minHeight: 300)
          .onDisappear { sessions.close(id) }
      }
    }
    .defaultSize(width: 1280, height: 800)
  }
}

/// The main window: sharing this Mac, the sessions open now, then the hosts to connect to, as a column of form cards
/// on the panel ground.
struct HomeView: View {
  let host: HostController
  let sessions: SessionStore
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 18) {
        HostPanel(controller: host)
        SessionList(sessions: sessions)
        HostList { connect($0) }
      }
      .padding(24)
      .frame(maxWidth: 560)
      .frame(maxWidth: .infinity)
    }
    .kitPane(.secondary)
    .frame(minWidth: 440, idealWidth: 480, minHeight: 420, idealHeight: 560)
    .task { DebugLaunch.apply(host: host, connect: connect) }
  }

  private func connect(_ target: DiscoveredHost) {
    let session = sessions.open(target)
    openWindow(id: "session", value: session.id)
  }
}

/// One stream in its own window; another of the host's windows opens as another stream in a new window.
struct SessionWindow: View {
  let session: ViewerSession
  let sessions: SessionStore
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    SessionView(session: session, openWindow: { window in
      let stream = sessions.open(session.host, window: window.id)
      openWindow(id: "session", value: stream.id)
    })
    .navigationTitle(session.title)
  }
}
