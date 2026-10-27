#if canImport(Network) && canImport(Darwin)
import Foundation
import Network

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

/// Lists Remote hosts on the local network.
public final class HostBrowser: @unchecked Sendable {
  private var browser: NWBrowser?
  private let queue = DispatchQueue(label: "dev.v57.remote.browser")

  public init() {}

  public func start(onChange: @escaping @Sendable ([DiscoveredHost]) -> Void) {
    let parameters = NWParameters()
    parameters.includePeerToPeer = true
    let browser = NWBrowser(for: .bonjour(type: QUICTransport.bonjourType, domain: nil), using: parameters)
    browser.browseResultsChangedHandler = { results, _ in
      let hosts = results.compactMap { result -> DiscoveredHost? in
        guard case .service(let name, _, _, _) = result.endpoint else { return nil }
        return DiscoveredHost(name: name, endpoint: result.endpoint)
      }
      onChange(hosts.sorted { $0.name < $1.name })
    }
    self.browser = browser
    browser.start(queue: queue)
  }

  public func stop() {
    browser?.cancel()
    browser = nil
  }
}
#else
import Foundation

// Off Apple platforms (Linux) the Network stand-in some packages bring would make `canImport(Network)` true above;
// Network.framework's QUIC and Bonjour are Apple's, so hosts there are typed in by address.

/// A host typed in by address.
public struct DiscoveredHost: Identifiable, Hashable, Sendable {
  public var id: String
  public var name: String
  public var hostName: String
  public var port: UInt16

  /// A host at a fixed address.
  public static func address(_ host: String, port: UInt16) -> DiscoveredHost {
    DiscoveredHost(id: "\(host):\(port)", name: host, hostName: host, port: port)
  }
}

/// Finds no hosts: there is no Bonjour browser here yet.
public final class HostBrowser: @unchecked Sendable {
  public init() {}
  public func start(onChange: @escaping @Sendable ([DiscoveredHost]) -> Void) { onChange([]) }
  public func stop() {}
}
#endif
