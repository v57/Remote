import ComponentKit
import Foundation
import Observation
import RemoteTransport

/// The hosts this device last streamed from, newest first, kept between launches for the host list's Recent card:
/// the order in `KitRecents`, the name, a typed address's port and the time of the last stream next to it in
/// UserDefaults. A session notes its host once its stream starts, so a host that never answered isn't listed.
@Observable
final class RecentHosts {
  static let shared = RecentHosts()

  struct Entry: Codable, Identifiable {
    /// The host's id (`DiscoveredHost.id`): the same one the directory finds it under.
    var id: String
    var name: String
    /// A host typed in as an address: its port (the name is the address). Nil for one found on the network, which
    /// can only be reached while the directory lists it.
    var port: UInt16?
    var lastConnected: Date
  }

  private static let detailsKey = "RemoteRecentHostDetails"
  private let recents = KitRecents(key: "RemoteRecentHosts")
  private var details: [String: Entry]

  init() {
    details =
      UserDefaults.standard.data(forKey: Self.detailsKey)
      .flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
    recents.keep { details[$0] != nil }
  }

  var entries: [Entry] { recents.ids.compactMap { details[$0] } }

  /// A stream from `host` just started.
  func note(_ host: DiscoveredHost) {
    details[host.id] = Entry(id: host.id, name: host.name, port: host.typedPort, lastConnected: Date())
    recents.note(host.id)
    // What fell off the end of the list goes with it.
    details = details.filter { recents.ids.contains($0.key) }
    if let data = try? JSONEncoder().encode(details) { UserDefaults.standard.set(data, forKey: Self.detailsKey) }
  }
}

extension DiscoveredHost {
  /// The port of a host made by `address(_:port:)` (its id is that address), nil for one the browser found.
  fileprivate var typedPort: UInt16? {
    guard let colon = id.lastIndex(of: ":"), let port = UInt16(id[id.index(after: colon)...]), port != 0,
      DiscoveredHost.address(name, port: port).id == id
    else { return nil }
    return port
  }
}
