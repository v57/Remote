#if os(macOS)
import AppKit
import ApplicationServices
import RemoteCore
import RemoteMacPrivate

/// The user interface elements of a window, through Accessibility: what an agent reads instead of pixels to find a
/// button, and what anchors (`click "Save"`) resolve against.
public enum AccessibilityElements {
  /// Elements of `pid`'s window `windowID` (its focused window when nil), frames relative to `origin` (the shared
  /// content's top-left corner, global points), in reading order, at most `limit`. With `overlays` (the shared
  /// window's frame), the app's other windows over that frame come first (its menus, popovers and sheets, which are
  /// on top), so a label finds the menu's row before anything under it.
  public static func list(
    pid: Int32, windowID: UInt32?, origin: CGPoint, overlays: CGRect? = nil, limit: Int = 600
  ) -> [UIElement] {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 1)
    guard let window = window(of: app, id: windowID) else { return [] }
    var out: [UIElement] = []
    if let overlays {
      let main = RMPWindowIDOfElement(window)
      for other in elements(app, kAXWindowsAttribute) where RMPWindowIDOfElement(other) != main {
        guard let frame = rect(other), frame.intersects(overlays) else { continue }
        walk(other, depth: 0, origin: origin, into: &out, limit: limit)
      }
    }
    walk(window, depth: 0, origin: origin, into: &out, limit: limit)
    return out
  }

  /// The frame (global points) of the pill macOS puts in the title bar of a window that's being shared, if it's there.
  public static func sharingIndicator(pid: Int32, windowID: UInt32) -> CGRect? {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.5)
    // A child of the shared window, or of a window of its own over the title bar.
    let shared = window(of: app, id: windowID)
    let windows = (shared.map { [$0] } ?? []) + elements(app, kAXWindowsAttribute)
    for window in windows {
      for child in elements(window, kAXChildrenAttribute) {
        let names = [kAXIdentifierAttribute, kAXDescriptionAttribute, kAXTitleAttribute, "AXLabel"]
        if names.contains(where: { string(child, $0) == "WindowSharingSessionButton" }) { return rect(child) }
      }
    }
    return nil
  }

  static func window(of app: AXUIElement, id: UInt32?) -> AXUIElement? {
    if let id {
      for window in elements(app, kAXWindowsAttribute) where RMPWindowIDOfElement(window) == id { return window }
    }
    var focused: CFTypeRef?
    if AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &focused) == .success,
      let focused, CFGetTypeID(focused) == AXUIElementGetTypeID()
    {
      return (focused as! AXUIElement)
    }
    return elements(app, kAXWindowsAttribute).first
  }

  private static func walk(_ element: AXUIElement, depth: Int, origin: CGPoint, into out: inout [UIElement], limit: Int) {
    guard out.count < limit, depth < 40 else { return }
    for child in elements(element, kAXChildrenAttribute) {
      guard out.count < limit else { return }
      let role = string(child, kAXRoleAttribute) ?? ""
      let subrole = string(child, kAXSubroleAttribute) ?? ""
      let label =
        [kAXTitleAttribute, kAXDescriptionAttribute, "AXLabel", kAXHelpAttribute, kAXIdentifierAttribute]
        .lazy.compactMap { string(child, $0) }.first { !$0.isEmpty } ?? ""
      var value = string(child, kAXValueAttribute) ?? ""
      if value.count > 200 { value = String(value.prefix(200)) + "…" }
      let frame = rect(child)
      let short = shortRole(role, subrole: subrole)
      // Groups and layout containers without a name only add depth; their children carry the meaning.
      let keep = !(short == "group" && label.isEmpty && value.isEmpty) && short != "unknown"
      if keep, let frame, frame.width > 0, frame.height > 0 {
        let enabled = bool(child, kAXEnabledAttribute) ?? true
        out.append(
          UIElement(
            role: short, label: label, value: label == value ? "" : value, x: frame.minX - origin.x,
            y: frame.minY - origin.y, width: frame.width, height: frame.height, depth: depth, enabled: enabled))
      }
      walk(child, depth: keep ? depth + 1 : depth, origin: origin, into: &out, limit: limit)
    }
  }

  /// Accessibility roles as short words agents and people both read (`AXButton` → `button`).
  static func shortRole(_ role: String, subrole: String) -> String {
    switch subrole {
    case "AXSwitch": return "switch"
    case "AXToggle": return "toggle"
    case "AXTabButton": return "tab"
    case "AXSearchField": return "searchfield"
    case "AXSecureTextField": return "securefield"
    default: break
    }
    switch role {
    case "AXButton": return "button"
    case "AXCheckBox": return "checkbox"
    case "AXRadioButton": return "radio"
    case "AXPopUpButton": return "popup"
    case "AXMenuButton": return "menubutton"
    case "AXComboBox": return "combobox"
    case "AXTextField": return "textfield"
    case "AXTextArea": return "textarea"
    case "AXStaticText": return "text"
    case "AXImage": return "image"
    case "AXLink": return "link"
    case "AXSlider": return "slider"
    case "AXGroup", "AXSplitGroup", "AXLayoutArea", "AXLayoutItem", "AXScrollArea", "AXSplitter": return "group"
    case "AXList", "AXOutline", "AXTable", "AXBrowser": return "list"
    case "AXRow": return "row"
    case "AXCell": return "cell"
    case "AXColumn": return "column"
    case "AXToolbar": return "toolbar"
    case "AXTabGroup": return "tabs"
    case "AXMenuItem": return "menuitem"
    case "AXMenu", "AXMenuBar": return "menu"
    case "AXProgressIndicator", "AXBusyIndicator": return "progress"
    case "AXHeading": return "heading"
    case "AXWebArea": return "webarea"
    case "AXSegmentedControl", "AXRadioGroup": return "segment"
    case "AXIncrementor", "AXStepper": return "stepper"
    case "AXDisclosureTriangle": return "disclosure"
    case "AXValueIndicator", "AXScrollBar", "AXGrowArea", "AXMatte": return "unknown"
    case "": return "unknown"
    default: return role.hasPrefix("AX") ? String(role.dropFirst(2)).lowercased() : role.lowercased()
    }
  }

  static func elements(_ element: AXUIElement, _ attribute: String) -> [AXUIElement] {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
      let array = value as? [AXUIElement]
    else { return [] }
    return array
  }

  static func string(_ element: AXUIElement, _ attribute: String) -> String? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success, let value else { return nil }
    if let s = value as? String { return s }
    if let n = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() { return n.stringValue }
    return nil
  }

  static func bool(_ element: AXUIElement, _ attribute: String) -> Bool? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
    return (value as? NSNumber)?.boolValue
  }

  static func rect(_ element: AXUIElement) -> CGRect? {
    var position: CFTypeRef?
    var size: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &position) == .success,
      AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &size) == .success,
      let position, let size, CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID()
    else { return nil }
    var p = CGPoint.zero
    var s = CGSize.zero
    AXValueGetValue(position as! AXValue, .cgPoint, &p)
    AXValueGetValue(size as! AXValue, .cgSize, &s)
    return CGRect(origin: p, size: s)
  }
}
#endif
