import ComponentKit
import RemoteUI
import SwiftUI

@main
struct RemoteApp: App {
  @State private var host = HostController()
  @State private var sessions = SessionStore()

  var body: some Scene {
    WindowGroup("Remote") {
      HomeView(host: host, sessions: sessions)
        .componentKit()
    }
    .windowResizability(.contentSize)

    WindowGroup("Session", id: "session", for: UUID.self) { $id in
      if let id, let session = sessions.session(id) {
        SessionView(session: session)
          .componentKit()
          .navigationTitle(session.host.name)
          .frame(minWidth: 480, minHeight: 300)
          .onDisappear { sessions.close(id) }
      }
    }
    .defaultSize(width: 1280, height: 800)
  }
}

struct HomeView: View {
  let host: HostController
  let sessions: SessionStore
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 24) {
        HostPanel(controller: host)
        HostList { connect($0) }
      }
      .padding(20)
    }
    .frame(width: 480)
    .frame(minHeight: 420)
    .task { DebugLaunch.apply(host: host, connect: connect) }
  }

  private func connect(_ target: DiscoveredHost) {
    let session = sessions.open(target)
    openWindow(id: "session", value: session.id)
  }
}
