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
    if ProcessInfo.processInfo.environment["REMOTE_DEBUG"] == "1" {
      var list: UnsafeMutablePointer<ifaddrs>?
      if getifaddrs(&list) == 0 {
        var next = list
        while let entry = next {
          if let address = entry.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET6) {
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            print("[remote.app] interface \(String(cString: entry.pointee.ifa_name)) \(String(cString: host))")
          }
          next = entry.pointee.ifa_next
        }
        freeifaddrs(list)
      }
    }
    let address = UserDefaults.standard.string(forKey: "RemoteConnect")
      ?? ProcessInfo.processInfo.environment["RemoteConnect"]
    guard let address, current == nil else { return }
    // host:port, or [IPv6%interface]:port.
    if address.hasPrefix("["), let close = address.firstIndex(of: "]") {
      let host = String(address[address.index(after: address.startIndex)..<close])
      let port = UInt16(address[close...].dropFirst(2)) ?? 47_990
      current = sessions.open(.address(host, port: port))
    } else {
      let parts = address.split(separator: ":")
      current = sessions.open(.address(String(parts[0]), port: parts.count > 1 ? UInt16(parts[1]) ?? 47_990 : 47_990))
    }
    #endif
  }
}
