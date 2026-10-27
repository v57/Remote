#if canImport(Network) && canImport(Darwin)
import Foundation
import Network
import PlatformDiscovery

/// A host found over Bonjour, or typed in by address.
public struct DiscoveredHost: Identifiable, Hashable, @unchecked Sendable {
  public var id: String
  public var name: String
  public var endpoint: NWEndpoint

  public init(name: String, endpoint: NWEndpoint) {
    self.id = "\(endpoint)"
    self.name = name
    self.endpoint = endpoint
  }

  /// A host at a fixed address (the simulator, or a host Bonjour can't see).
  public static func address(_ host: String, port: UInt16) -> DiscoveredHost {
    DiscoveredHost(name: host, endpoint: .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!))
  }

  public static func == (a: DiscoveredHost, b: DiscoveredHost) -> Bool { a.id == b.id }
  public func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// Lists Remote hosts on the local network (PlatformDiscovery's DNS-SD browser, peer-to-peer links included); each
/// is a Bonjour service endpoint, which Network.framework resolves when connecting.
public final class HostBrowser: @unchecked Sendable {
  private var browser: ServiceBrowser?

  public init() {}

  public func start(onChange: @escaping @Sendable ([DiscoveredHost]) -> Void) {
    let browser = ServiceBrowser(type: QUICTransport.bonjourType)
    browser.includesPeerToPeer = true
    browser.start { services in
      onChange(
        services.map { service in
          DiscoveredHost(
            name: service.name,
            endpoint: .service(name: service.name, type: service.type, domain: service.domain, interface: nil))
        })
    }
    self.browser = browser
  }

  public func stop() {
    browser?.stop()
    browser = nil
  }
}
#else
import Foundation
#if canImport(PlatformDiscovery)
import PlatformDiscovery
#endif

// Off Apple platforms (Linux) the Network stand-in some packages bring would make `canImport(Network)` true above;
// Network.framework's QUIC is Apple's, so hosts here are host names or addresses and ports.

/// A host found on the local network, or typed in by address.
public struct DiscoveredHost: Identifiable, Hashable, Sendable {
  public var id: String
  public var name: String
  /// What to connect to: the host's address (IPv4 first) or name.
  public var hostName: String
  public var port: UInt16

  /// A host at a fixed address.
  public static func address(_ host: String, port: UInt16) -> DiscoveredHost {
    DiscoveredHost(id: "\(host):\(port)", name: host, hostName: host, port: port)
  }
}

/// The DNS-SD service type Remote hosts advertise (QUICTransport.bonjourType on Apple platforms).
public let remoteServiceType = "_v57remote._udp"

#if canImport(PlatformDiscovery)
/// Lists Remote hosts on the local network (PlatformDiscovery's browser: the avahi-daemon on Linux), the Macs, PCs and
/// Linux machines sharing alike.
public final class HostBrowser: @unchecked Sendable {
  private var browser: ServiceBrowser?

  public init() {}

  public func start(onChange: @escaping @Sendable ([DiscoveredHost]) -> Void) {
    let browser = ServiceBrowser(type: remoteServiceType)
    browser.start { services in
      onChange(
        services.map { service in
          DiscoveredHost(
            id: service.id, name: service.name, hostName: service.addresses.first ?? service.hostName,
            port: service.port)
        })
    }
    self.browser = browser
  }

  public func stop() {
    browser?.stop()
    browser = nil
  }
}

/// Advertises this machine's host on the local network, so viewers list it (Apple hosts advertise with their
/// listener instead).
public final class HostAdvertiser: @unchecked Sendable {
  private var advertiser: ServiceAdvertiser?

  public init() {}

  /// `name` is how viewers list it (the device's name); `onEvent` says whether it is on the network.
  public func start(name: String, port: UInt16, onEvent: (@Sendable (ServiceAdvertiserEvent) -> Void)? = nil) {
    stop()
    let advertiser = ServiceAdvertiser(name: name, type: remoteServiceType, port: port)
    advertiser.start(onEvent: onEvent)
    self.advertiser = advertiser
  }

  public func stop() {
    advertiser?.stop()
    advertiser = nil
  }
}
#else
/// Finds no hosts (Windows: no DNS-SD library here yet); hosts are typed in.
public final class HostBrowser: @unchecked Sendable {
  public init() {}
  public func start(onChange: @escaping @Sendable ([DiscoveredHost]) -> Void) { onChange([]) }
  public func stop() {}
}
#endif
#endif
