import Foundation
import RemoteUI

/// Debug builds take launch arguments for runs without clicking:
/// `-RemoteShare display|test|window` starts sharing (the test pattern needs no permission); with `window`,
/// `-RemoteWindow <app name>` picks that app's front window and `-RemotePlacement inplace|hidden` where it goes,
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
      host.source = share == "test" ? .testPattern : share == "window" ? .window : .display
      if host.source == .window {
        host.reloadWindows()
        let app = defaults.string(forKey: "RemoteWindow") ?? ""
        host.windowID = host.windows.first { $0.appName == app }?.id
        host.usesVirtualDisplay = defaults.string(forKey: "RemotePlacement") != "inplace"
      }
      host.start()
    }
    if let address = defaults.string(forKey: "RemoteConnect") {
      let parts = address.split(separator: ":")
      connect(.address(String(parts[0]), port: parts.count > 1 ? UInt16(parts[1]) ?? 47_990 : 47_990))
    }
    #endif
  }
}
