#if os(macOS)
import AppKit
import ApplicationServices
import CoreGraphics
import RemoteMacPrivate

/// A window on this Mac that can be shared.
public struct HostWindow: Identifiable, Hashable, Sendable {
  public let id: UInt32
  public let processID: Int32
  public let appName: String
  public let title: String
  /// Global coordinates in points, top-left origin.
  public let frame: CGRect
  public let isOnScreen: Bool

  public var displayName: String { title.isEmpty ? appName : "\(appName) — \(title)" }
}

public enum HostWindows {
  /// Normal app windows, including minimized and hidden ones, front to back; this app's own are left out.
  public static func list() -> [HostWindow] {
    let own = getpid()
    let info = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    return info.compactMap { entry in
      guard (entry[kCGWindowLayer as String] as? Int) == 0,
        let id = entry[kCGWindowNumber as String] as? UInt32,
        let pid = entry[kCGWindowOwnerPID as String] as? Int32, pid != own,
        let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
        let bounds = CGRect(dictionaryRepresentation: boundsDict),
        bounds.width >= 120, bounds.height >= 80
      else { return nil }
      let app = entry[kCGWindowOwnerName as String] as? String ?? "?"
      guard !["Window Server", "Dock", "Control Center", "Notification Center"].contains(app) else { return nil }
      let title = entry[kCGWindowName as String] as? String ?? ""
      let isOnScreen = entry[kCGWindowIsOnscreen as String] as? Bool ?? false
      // Off screen without a title is an app's hidden helper window (Safari keeps a 500×500 one), not a window the
      // user would share; minimized windows and windows on other Spaces keep their titles.
      guard isOnScreen || !title.isEmpty else { return nil }
      return HostWindow(id: id, processID: pid, appName: app, title: title, frame: bounds, isOnScreen: isOnScreen)
    }
  }

  /// A window's frame now (global points, top-left origin), or nil when it's gone.
  public static func frame(of id: UInt32) -> CGRect? {
    let info = CGWindowListCreateDescriptionFromArray([NSNumber(value: id)] as CFArray) as? [[String: Any]] ?? []
    guard let boundsDict = info.first?[kCGWindowBounds as String] as? NSDictionary else { return nil }
    return CGRect(dictionaryRepresentation: boundsDict)
  }

  /// Every on-screen window's id, front to back.
  public static func frontToBack() -> [UInt32] {
    let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
      as? [[String: Any]] ?? []
    return info.compactMap { $0[kCGWindowNumber as String] as? UInt32 }
  }

  /// The on-screen windows of `processID` (its windows, menus, popovers and sheets), front to back.
  public static func onScreenWindows(of processID: Int32) -> [UInt32] {
    let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
      as? [[String: Any]] ?? []
    return info.compactMap { entry in
      (entry[kCGWindowOwnerPID as String] as? Int32) == processID ? entry[kCGWindowNumber as String] as? UInt32 : nil
    }
  }

  /// The frontmost on-screen window of `processID` under `point`, for routing a click to the right window (a
  /// menu or popover belongs to the app but isn't the shared window).
  public static func window(of processID: Int32, at point: CGPoint) -> UInt32? {
    let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
      as? [[String: Any]] ?? []
    for entry in info {
      guard (entry[kCGWindowOwnerPID as String] as? Int32) == processID,
        let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
        let bounds = CGRect(dictionaryRepresentation: boundsDict), bounds.contains(point),
        let id = entry[kCGWindowNumber as String] as? UInt32
      else { continue }
      return id
    }
    return nil
  }
}

/// Moves and un-minimizes another app's window through Accessibility (public; needs the Accessibility permission).
public final class WindowMover: @unchecked Sendable {
  public let processID: Int32
  public let windowID: UInt32
  let element: AXUIElement

  public init?(processID: Int32, windowID: UInt32) {
    self.processID = processID
    self.windowID = windowID
    let app = AXUIElementCreateApplication(processID)
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
      let windows = value as? [AXUIElement],
      let match = windows.first(where: { RMPWindowIDOfElement($0) == windowID })
    else { return nil }
    element = match
  }

  public var isMinimized: Bool {
    get { (attribute(kAXMinimizedAttribute) as? Bool) ?? false }
    set { AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, newValue as CFBoolean) }
  }

  public var frame: CGRect {
    var origin = CGPoint.zero
    var size = CGSize.zero
    if let v = attribute(kAXPositionAttribute) { AXValueGetValue(v as! AXValue, .cgPoint, &origin) }
    if let v = attribute(kAXSizeAttribute) { AXValueGetValue(v as! AXValue, .cgSize, &size) }
    return CGRect(origin: origin, size: size)
  }

  public func move(to frame: CGRect) {
    var origin = frame.origin
    var size = frame.size
    if let position = AXValueCreate(.cgPoint, &origin) {
      AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, position)
    }
    if let value = AXValueCreate(.cgSize, &size) {
      AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value)
    }
  }

  /// The process's key window (its focused window), for handing key status over without activating.
  public static func keyWindow(of processID: Int32) -> UInt32? {
    let app = AXUIElementCreateApplication(processID)
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &value) == .success, let value
    else { return nil }
    let id = RMPWindowIDOfElement(value as! AXUIElement)
    return id == 0 ? nil : id
  }

  private func attribute(_ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
  }
}
#endif
