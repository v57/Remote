import Foundation
import RemoteUI

/// Debug builds take launch arguments for runs without clicking:
/// `-RemoteShare display|test` starts sharing (the test pattern needs no permission),
/// `-RemoteAutoApprove YES` approves every viewer, `-RemoteConnect host:port` opens a session,
/// `-RemoteLocalOnly YES` shares to this Mac only, without Bonjour (no local network or firewall prompts).
enum DebugLaunch {
  static func apply(host: HostController, connect: (DiscoveredHost) -> Void) {
    #if DEBUG
    let defaults = UserDefaults.standard
    if defaults.bool(forKey: "RemoteAutoApprove") { host.approvesEveryone = true }
    if defaults.bool(forKey: "RemoteLocalOnly") {
      host.advertises = false
      host.loopbackOnly = true
    }
    if let share = defaults.string(forKey: "RemoteShare") {
      host.source = share == "test" ? .testPattern : .display
      host.start()
    }
    if let address = defaults.string(forKey: "RemoteConnect") {
      let parts = address.split(separator: ":")
      connect(.address(String(parts[0]), port: parts.count > 1 ? UInt16(parts[1]) ?? 47_990 : 47_990))
    }
    #endif
  }
}
