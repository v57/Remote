import Foundation
import RemoteUI
#if os(macOS)
import CoreGraphics
#endif

/// Debug builds take launch arguments for runs without clicking:
/// `-RemoteShare display|test|stress|demo|window|windows` starts sharing (`demo`: a small app drawn in pixels for
/// the agent tools) (`windows`: viewers pick windows, each its own
/// stream) (the test pattern needs no permission; `stress` is the
/// pattern at 2560×1600 with moving noise, which keeps the stream at its bitrate cap); with `window`,
/// `-RemoteWindow <app name>` picks that app's front window (`-RemoteWindowPID <pid>`: that process's, for one copy
/// of an app beside another of the same name) and `-RemotePlacement inplace|menus|hidden` where it goes
/// (`menus`: in place with the app's menus, popovers and sheets over it; with `windows` too),
/// `-RemoteAutoApprove YES` approves every viewer, `-RemoteConnect host:port` opens a session,
/// `-RemoteLocalOnly YES` shares to this Mac only, without Bonjour (no local network or firewall prompts),
/// `-RemotePort <port>` listens there instead of 47990 (a second host beside another),
/// `-RemoteBitrate <bits per second>` caps the stream's bitrate and `-RemoteScaling NO` keeps the full resolution
/// however low it goes (to compare with a smaller picture upscaled on the viewer), `-RemoteLocalMouse YES` focuses a
/// shared window and moves the pointer for its input instead of sending it in the background,
/// `-RemoteAgentToken <token>` lets remote-cli `--token` in without pairing and `-RemoteHostTools YES` allows its
/// launch, quit, logs and clipboard commands.
enum DebugLaunch {
  static func apply(host: HostController, connect: (DiscoveredHost) -> Void) {
    #if DEBUG
    let defaults = UserDefaults.standard
    if defaults.bool(forKey: "RemoteAutoApprove") { host.approvesEveryone = true }
    if defaults.bool(forKey: "RemoteLocalOnly") {
      host.advertises = false
      host.loopbackOnly = true
    }
    let port = defaults.integer(forKey: "RemotePort")
    if (1...65535).contains(port) { host.listenPort = UInt16(port) }
    let bitrate = defaults.integer(forKey: "RemoteBitrate")
    if bitrate > 0 { host.bitrate = bitrate }
    if defaults.object(forKey: "RemoteScaling") != nil { host.scalesResolution = defaults.bool(forKey: "RemoteScaling") }
    if defaults.object(forKey: "RemoteLocalMouse") != nil {
      host.controlsLikeLocalMouse = defaults.bool(forKey: "RemoteLocalMouse")
    }
    host.agentToken = defaults.string(forKey: "RemoteAgentToken")
    host.hostTools = defaults.bool(forKey: "RemoteHostTools")
    if let share = defaults.string(forKey: "RemoteShare") {
      host.source =
        switch share {
        case "test", "stress": .testPattern
        case "demo": .demo
        case "window": .window
        case "windows": .anyWindow
        default: .display
        }
      host.stressPattern = share == "stress"
      if host.source == .window || host.source == .anyWindow {
        host.reloadWindows()
        let app = defaults.string(forKey: "RemoteWindow") ?? ""
        let pid = defaults.integer(forKey: "RemoteWindowPID")
        if pid > 0 {
          #if os(macOS)
          let ids = Set(host.windows.map(\.id))
          host.windowID = frontWindows(of: Int32(pid)).first { ids.contains($0) }
          #endif
        } else {
          host.windowID = host.windows.first { $0.appName == app }?.id
        }
        let placement = defaults.string(forKey: "RemotePlacement")
        host.usesVirtualDisplay = placement != "inplace" && placement != "menus"
        host.capturesMenus = placement == "menus"
      }
      host.start()
    }
    if let address = defaults.string(forKey: "RemoteConnect") {
      let parts = address.split(separator: ":")
      connect(.address(String(parts[0]), port: parts.count > 1 ? UInt16(parts[1]) ?? 47_990 : 47_990))
    }
    #endif
  }

  #if os(macOS)
  /// The process's windows on screen, front to back.
  private static func frontWindows(of pid: Int32) -> [UInt32] {
    let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
      as? [[String: Any]] ?? []
    return info.compactMap { entry in
      guard (entry[kCGWindowLayer as String] as? Int) == 0, (entry[kCGWindowOwnerPID as String] as? Int32) == pid
      else { return nil }
      return entry[kCGWindowNumber as String] as? UInt32
    }
  }
  #endif
}
