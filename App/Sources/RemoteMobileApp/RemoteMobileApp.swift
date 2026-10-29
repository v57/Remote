// The iPhone and iPad app (a viewer); its entry point is App/Sources/RemoteMobile/RemoteMobileMain.swift. iOS only:
// App/Package.swift builds this library on the Mac too (swift build), where fullScreenCover does not exist.
#if os(iOS)
import ComponentKit
import RemoteUI
import SwiftUI

public struct RemoteMobileApp: App {
  @State private var sessions = SessionStore()
  /// The streams open to a host (one per window) and the one in front; the others are paused.
  @State private var streams: [ViewerSession] = []
  @State private var front: UUID?

  public init() {}

  public var body: some Scene {
    WindowGroup {
      NavigationStack {
        ScrollView {
          HostList { open(sessions.open($0)) }
            .padding(16)
            .frame(maxWidth: 600)
        }
        .navigationTitle("Remote")
      }
      .fullScreenCover(isPresented: Binding(get: { !streams.isEmpty }, set: { if !$0 { closeAll() } })) {
        StreamTabs(streams: streams, front: $front, close: close) { window in
          guard let host = streams.first?.host else { return }
          open(sessions.open(host, window: window.id))
        }
        .componentKit()
        .persistentSystemOverlays(.hidden)
      }
      .componentKit()
      .task { debugConnect() }
      .onChange(of: front) { for stream in streams { stream.isShown = stream.id == front } }
      #if DEBUG
      // `RemoteOpenWindows` = "Safari,Finder" (Debug): once the first stream's host lists its windows, those apps'
      // windows open as more tabs.
      .onChange(of: streams.first?.windows ?? []) { _, list in
        // `RemoteSelectWindow` = "<title prefix>" switches the first stream to that window.
        if let title = debugValue("RemoteSelectWindow"), let window = list.first(where: { $0.title.hasPrefix(title) }) {
          streams.first?.selectWindow(window.id)
        }
        guard let apps = debugValue("RemoteOpenWindows")?.split(separator: ",").map(String.init),
          let host = streams.first?.host, streams.count == 1
        else { return }
        for window in list where apps.contains(window.app) { open(sessions.open(host, window: window.id)) }
      }
      .onChange(of: streams.first?.isStreaming ?? false) { _, streaming in
        let asks = debugValue("RemoteOpenWindows") != nil || debugValue("RemoteSelectWindow") != nil
        if streaming, asks, streams.count == 1 { streams.first?.requestWindows() }
      }
      #endif
    }
  }

  private func open(_ session: ViewerSession) {
    streams.append(session)
    front = session.id
  }

  private func close(_ session: ViewerSession) {
    sessions.close(session.id)
    streams.removeAll { $0.id == session.id }
    if front == session.id { front = streams.last?.id }
  }

  private func closeAll() {
    for stream in streams { sessions.close(stream.id) }
    streams = []
    front = nil
  }

  private func debugValue(_ key: String) -> String? {
    UserDefaults.standard.string(forKey: key) ?? ProcessInfo.processInfo.environment[key]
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
    guard let address, streams.isEmpty else { return }
    // host:port, or [IPv6%interface]:port.
    if address.hasPrefix("["), let close = address.firstIndex(of: "]") {
      let host = String(address[address.index(after: address.startIndex)..<close])
      let port = UInt16(address[close...].dropFirst(2)) ?? 47_990
      open(sessions.open(.address(host, port: port)))
    } else {
      let parts = address.split(separator: ":")
      open(sessions.open(.address(String(parts[0]), port: parts.count > 1 ? UInt16(parts[1]) ?? 47_990 : 47_990)))
    }
    #endif
  }
}

/// The streams to one host as tabs over the picture: the front one streams, the others wait paused on the host.
struct StreamTabs: View {
  let streams: [ViewerSession]
  @Binding var front: UUID?
  let close: (ViewerSession) -> Void
  let openWindow: (WindowInfo) -> Void

  var body: some View {
    VStack(spacing: 0) {
      if streams.count > 1 {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 6) {
            ForEach(streams) { stream in
              StreamTab(stream: stream, isFront: stream.id == front, select: { front = stream.id }, close: { close(stream) })
            }
          }
          .padding(.horizontal, 8)
          .padding(.vertical, 6)
        }
        .background(Color.black)
      }
      if let stream = streams.first(where: { $0.id == front }) ?? streams.first {
        SessionView(session: stream, onClose: { close(stream) }, openWindow: openWindow)
          .id(stream.id)
      }
    }
    .background(Color.black)
  }
}

/// One stream's tab: its window's title, and a close button.
struct StreamTab: View {
  let stream: ViewerSession
  let isFront: Bool
  let select: () -> Void
  let close: () -> Void

  var body: some View {
    HStack(spacing: 4) {
      if isFront {
        Button(stream.title, action: select).buttonStyle(.kitPrimary)
      } else {
        Button(stream.title, action: select).buttonStyle(.kit)
      }
      Button("Close", systemImage: "xmark", action: close).labelStyle(.iconOnly).buttonStyle(.kit)
    }
  }
}
#endif
