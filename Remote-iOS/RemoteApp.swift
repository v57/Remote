import ComponentKit
import RemoteUI
import SwiftUI

@main
struct RemoteApp: App {
  @State private var sessions = SessionStore()
  @State private var current: ViewerSession?

  var body: some Scene {
    WindowGroup {
      NavigationStack {
        ScrollView {
          HostList { current = sessions.open($0) }
            .padding(16)
            .frame(maxWidth: 600)
        }
        .navigationTitle("Remote")
      }
      .fullScreenCover(item: $current) { session in
        SessionView(session: session) {
          sessions.close(session.id)
          current = nil
        }
        .componentKit()
        .persistentSystemOverlays(.hidden)
      }
      .componentKit()
      .task { debugConnect() }
    }
  }

  /// Debug builds connect at launch to `-RemoteConnect host:port` (or `SIMCTL_CHILD_RemoteConnect`).
  private func debugConnect() {
    #if DEBUG
    let address = UserDefaults.standard.string(forKey: "RemoteConnect")
      ?? ProcessInfo.processInfo.environment["RemoteConnect"]
    guard let address, current == nil else { return }
    let parts = address.split(separator: ":")
    current = sessions.open(.address(String(parts[0]), port: parts.count > 1 ? UInt16(parts[1]) ?? 47_990 : 47_990))
    #endif
  }
}
