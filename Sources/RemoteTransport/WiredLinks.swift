#if canImport(Network) && canImport(Darwin)
import Foundation
import Network
import RemoteCore

/// Wired links between two devices: a USB cable between a Mac and an iPad is a network link (the Mac's "USB
/// Ethernet" interface and one on the iPad) with only IPv6 link-local addresses. Over Wi-Fi the video lost 10–13% of
/// its datagrams where the cable lost none (2026-10-24), so a viewer on Wi-Fi moves to the cable when there is one.
///
/// Network.framework doesn't list link-local-only interfaces (no route, so no path and no type), so the links come
/// from `getifaddrs`: `en` interfaces that are up with a link-local address, less the ones Network.framework reports
/// as Wi-Fi.
public enum WiredLinks {
  /// This device's wired links: interface name and link-local address (without a scope).
  public static func local() -> [(interface: String, address: String)] {
    let wifi = wifiInterfaces()
    return linkLocalAddresses().filter { $0.interface.hasPrefix("en") && !wifi.contains($0.interface) }
  }

  /// Link-local addresses of this device's wired links, for the viewer.
  public static func localAddresses() -> [String] { local().map(\.address) }

  /// Whether `endpoint` is a link-local IPv6 address (a connection over a wired link).
  public static func isLinkLocal(_ endpoint: NWEndpoint?) -> Bool {
    guard case .hostPort(.ipv6(let address), _) = endpoint else { return false }
    return address.isLinkLocal
  }

  static func wifiInterfaces() -> Set<String> {
    let monitor = NWPathMonitor()
    let done = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var names: Set<String> = []
    monitor.pathUpdateHandler = { path in
      names = Set(path.availableInterfaces.filter { $0.type == .wifi || $0.type == .cellular }.map(\.name))
      done.signal()
    }
    monitor.start(queue: DispatchQueue(label: "dev.v57.remote.interfaces"))
    _ = done.wait(timeout: .now() + 0.5)
    monitor.cancel()
    return names
  }

  static func linkLocalAddresses() -> [(interface: String, address: String)] {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0 else { return [] }
    defer { freeifaddrs(list) }
    var out: [(String, String)] = []
    var next = list
    while let entry = next {
      next = entry.pointee.ifa_next
      let flags = Int32(entry.pointee.ifa_flags)
      guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0,
        let address = entry.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET6)
      else { continue }
      let isLinkLocal = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { a in
        a.pointee.sin6_addr.__u6_addr.__u6_addr8.0 == 0xFE && a.pointee.sin6_addr.__u6_addr.__u6_addr8.1 & 0xC0 == 0x80
      }
      guard isLinkLocal else { continue }
      var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
      guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0
      else { continue }
      let text = String(cString: host)
      out.append((String(cString: entry.pointee.ifa_name), String(text.prefix { $0 != "%" })))
    }
    return out
  }
}

/// The viewer's side: while connected over something else, offers a connection to each of the host's wired
/// addresses over each of this device's wired links; `RemoteViewer.move(to:)` keeps the first that reaches the same
/// host. Looks again every few seconds, for a cable plugged in later.
public final class WiredLinkFinder: @unchecked Sendable {
  private let links: HostLinks
  private let identity: DeviceIdentity
  private let offer: @Sendable ([any Connection]) -> Void
  private let queue = DispatchQueue(label: "dev.v57.remote.wired-links")
  private var timer: DispatchSourceTimer?
  private var tried: Set<String> = []

  public init(links: HostLinks, identity: DeviceIdentity, offer: @escaping @Sendable ([any Connection]) -> Void) {
    self.links = links
    self.identity = identity
    self.offer = offer
  }

  public func start() {
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now(), repeating: 3)
    timer.setEventHandler { [weak self] in self?.look() }
    timer.resume()
    self.timer = timer
  }

  public func stop() { timer?.cancel() }

  private func look() {
    let interfaces = Set(WiredLinks.local().map(\.interface))
    // An unplugged cable may come back: forget what was tried on links that are gone.
    tried = tried.filter { pair in interfaces.contains { pair.hasSuffix("%\($0)") } }
    var connections: [any Connection] = []
    for interface in interfaces.sorted() {
      for address in links.addresses where tried.insert("\(address)%\(interface)").inserted {
        guard let ip = IPv6Address("\(address)%\(interface)"), let port = NWEndpoint.Port(rawValue: links.port) else {
          continue
        }
        connections.append(QUICConnection(client: .hostPort(host: .ipv6(ip), port: port), identity: identity))
      }
    }
    if !connections.isEmpty {
      remoteLog("links", "trying \(connections.count) wired links over \(interfaces.sorted()) to \(links.addresses)")
      offer(connections)
    }
  }
}
#endif
