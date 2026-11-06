import Foundation
import RemoteCore

/// Records what it would inject. Tests use it, and a host started for debugging, so nothing touches the real cursor.
public final class RecordingInjector: InputInjector, @unchecked Sendable {
  private let lock = NSLock()
  private var recorded: [InputEvent] = []
  public var onEvent: (@Sendable (InputEvent) -> Void)?

  public init() {}

  public var events: [InputEvent] { lock.withLock { recorded } }

  public func inject(_ event: InputEvent, into geometry: CaptureGeometry) {
    lock.withLock { recorded.append(event) }
    onEvent?(event)
  }
}

#if os(macOS)
import AppKit
import ApplicationServices
import CoreGraphics

/// Takeover-mode input for a whole display: events go into the HID stream, so they move the real cursor and reach
/// the frontmost app (Ideas/Remote Input.md). Needs the Accessibility permission. The background-window ladder
/// (per-process events, SkyLight, AX actions) comes later.
public final class DisplayInjector: InputInjector, @unchecked Sendable {
  private let source = CGEventSource(stateID: .privateState)
  private let lock = NSLock()
  private var buttons: Set<MouseButton> = []
  private var modifiers: KeyModifiers = []
  private var lastPoint = CGPoint.zero

  public init() {}

  /// Whether this process may post events; `prompt` shows the system's Accessibility request.
  public static func isTrusted(prompt: Bool) -> Bool {
    let options = ["AXTrustedCheckOptionPrompt": prompt] as CFDictionary
    return AXIsProcessTrustedWithOptions(options)
  }

  public func inject(_ event: InputEvent, into geometry: CaptureGeometry) {
    lock.lock()
    defer { lock.unlock() }
    switch event {
    case .pointerMove(let x, let y):
      let p = point(geometry, x, y)
      lastPoint = p
      let type: CGEventType =
        buttons.contains(.left) ? .leftMouseDragged : buttons.contains(.right) ? .rightMouseDragged
        : buttons.contains(.middle) ? .otherMouseDragged : .mouseMoved
      post(CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: cgButton(buttons.first ?? .left)))
    case .pointerButton(let button, let down, let x, let y, let clicks):
      let p = point(geometry, x, y)
      lastPoint = p
      if down { buttons.insert(button) } else { buttons.remove(button) }
      let type: CGEventType =
        switch (button, down) {
        case (.left, true): .leftMouseDown
        case (.left, false): .leftMouseUp
        case (.right, true): .rightMouseDown
        case (.right, false): .rightMouseUp
        case (.middle, true): .otherMouseDown
        case (.middle, false): .otherMouseUp
        }
      let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: cgButton(button))
      e?.setIntegerValueField(.mouseEventClickState, value: Int64(max(clicks, 1)))
      post(e)
    case .scroll(let dx, let dy, let continuous, let phase):
      let e = CGEvent(
        scrollWheelEvent2Source: source, units: continuous ? .pixel : .line, wheelCount: 2,
        wheel1: Int32(dy.rounded()), wheel2: Int32(dx.rounded()), wheel3: 0)
      e?.location = lastPoint
      if continuous, let e { Self.describe(e, dx: dx, dy: dy, phase: phase) }
      post(e)
    case .key(let usage, let down, let mods):
      guard let key = KeyCodes.macVirtualKeyByUsage[usage] else { return }
      if let modifier = KeyCodes.modifier(forUsage: usage), modifier != .capsLock {
        if down { modifiers.insert(modifier) } else { modifiers.remove(modifier) }
      } else {
        modifiers = mods.subtracting(.capsLock).union(modifiers.intersection(.capsLock))
      }
      let e = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down)
      e?.flags = Self.flags(modifiers.union(mods.intersection(.capsLock)))
      post(e)
    case .text(let text):
      let units = Array(text.utf16)
      // Keyboard events carry at most about 20 UTF-16 units of text.
      for start in stride(from: 0, to: units.count, by: 16) {
        let chunk = Array(units[start..<min(start + 16, units.count)])
        for down in [true, false] {
          let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
          e?.flags = []
          chunk.withUnsafeBufferPointer { e?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: $0.baseAddress) }
          post(e)
        }
      }
    }
  }

  /// Releases everything a viewer still holds (disconnect, lost control).
  public func releaseAll(into geometry: CaptureGeometry) {
    let held = lock.withLock { buttons }
    for b in held { inject(.pointerButton(b, down: false, x: 0, y: 0, clicks: 1), into: geometry) }
    lock.withLock { modifiers = [] }
  }

  private func point(_ g: CaptureGeometry, _ x: Float, _ y: Float) -> CGPoint {
    let p = g.point(x: x, y: y)
    return CGPoint(x: p.x, y: p.y)
  }

  private func cgButton(_ b: MouseButton) -> CGMouseButton {
    switch b {
    case .left: .left
    case .right: .right
    case .middle: .center
    }
  }

  /// A trackpad scroll's fine-grained deltas (a fraction of a point still moves the page; the wheel fields round it
  /// away) and its place in the gesture or the momentum after it, as the system's own trackpad events carry them.
  static func describe(_ e: CGEvent, dx: Float, dy: Float, phase: ScrollPhase) {
    e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
    e.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: Double(dy))
    e.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: Double(dx))
    e.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: Double(dy))
    e.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: Double(dx))
    // kCGScrollPhaseBegan 1, Changed 2, Ended 4, Cancelled 8; kCGMomentumScrollPhaseBegin 1, Continue 2, End 3.
    let (scroll, momentum): (Int64, Int64) =
      switch phase {
      case .none: (0, 0)
      case .began: (1, 0)
      case .changed: (2, 0)
      case .ended: (4, 0)
      case .cancelled: (8, 0)
      case .momentumBegan: (0, 1)
      case .momentum: (0, 2)
      case .momentumEnded: (0, 3)
      }
    e.setIntegerValueField(.scrollWheelEventScrollPhase, value: scroll)
    e.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
  }

  static func flags(_ m: KeyModifiers) -> CGEventFlags {
    var f: CGEventFlags = []
    if m.contains(.shift) { f.insert(.maskShift) }
    if m.contains(.control) { f.insert(.maskControl) }
    if m.contains(.option) { f.insert(.maskAlternate) }
    if m.contains(.command) { f.insert(.maskCommand) }
    if m.contains(.capsLock) { f.insert(.maskAlphaShift) }
    return f
  }

  private func post(_ event: CGEvent?) {
    event?.post(tap: .cghidEventTap)
  }
}
#endif

#if os(macOS)
import RemoteMacPrivate

/// Input into one app's window while the user keeps working elsewhere (Ideas/Remote Input.md, the background ladder):
/// events go to that process alone, so the cursor doesn't move and the app isn't activated. Before the first click
/// or key, the window becomes the app's key window without activating it. Clicks are aimed at whichever window of
/// the app is under the point, so its menus and popovers work too.
///
/// Known gaps (no background path exists): native drag-and-drop, NSMenu tracking, hover from tracking areas, and
/// games that read raw HID. Chromium needs an authentication message for keys on macOS 14+ that isn't sent yet.
public final class WindowInjector: InputInjector, @unchecked Sendable {
  private let source = CGEventSource(stateID: .privateState)
  private let lock = NSLock()
  private var buttons: Set<MouseButton> = []
  private var modifiers: KeyModifiers = []
  private var lastPoint = CGPoint.zero
  /// The window under the last click, with its frame, for the events that follow.
  private var target: (id: UInt32, frame: CGRect)?
  private var keyWindow: (pid: Int32, window: UInt32)?
  private var clickGroup: Int64 = 0
  /// A left click on a web page's element, pressed through Accessibility when the button comes up: a page in an
  /// inactive app ignores raw clicks (each is a first click), and this needs neither focus nor the pointer, as
  /// Claude's computer use does it. Moving before the button comes up turns it back into a raw drag.
  private var pendingPress: (element: AXUIElement, at: CGPoint, window: (id: UInt32, frame: CGRect)?)?
  private var woken: Int32?

  public init() {}

  public func inject(_ event: InputEvent, into geometry: CaptureGeometry) {
    guard let pid = geometry.processID else { return }
    lock.lock()
    defer { lock.unlock() }
    switch event {
    case .pointerMove(let x, let y):
      let p = point(geometry, x, y)
      lastPoint = p
      if let pending = pendingPress, hypot(p.x - pending.at.x, p.y - pending.at.y) > 6 {
        // A drag after all: press the button where it went down, then carry on raw.
        pendingPress = nil
        postMouse(.mouseMoved, at: pending.at, button: .left, clicks: 0, pid: pid, window: pending.window, subtype: 3)
        postMouse(.leftMouseDown, at: pending.at, button: .left, clicks: 1, pid: pid, window: pending.window, subtype: 3)
      } else if pendingPress != nil {
        return
      }
      let type: CGEventType =
        buttons.contains(.left) ? .leftMouseDragged : buttons.contains(.right) ? .rightMouseDragged
        : buttons.contains(.middle) ? .otherMouseDragged : .mouseMoved
      if woken != pid {
        // Wake the app's accessibility tree ahead of the first click (WebKit builds it in the background).
        woken = pid
        DispatchQueue.global(qos: .userInitiated).async { Self.wake(pid) }
      }
      if let pending = pendingPress {
        guard hypot(p.x - pending.at.x, p.y - pending.at.y) > 6 else { return }
        // A drag after all: press the button where it went down, then carry on raw.
        pendingPress = nil
        postMouse(.mouseMoved, at: pending.at, button: .left, clicks: 0, pid: pid, window: pending.window, subtype: 3)
        postMouse(.leftMouseDown, at: pending.at, button: .left, clicks: 1, pid: pid, window: pending.window, subtype: 3)
      }
      // Moves keep the window found at the last click; looking it up per move would cost too much.
      let window = target ?? fallbackTarget(geometry)
      postMouse(type, at: p, button: buttons.first ?? .left, clicks: 0, pid: pid, window: window, subtype: 0)
    case .pointerButton(let button, let down, let x, let y, let clicks):
      let p = point(geometry, x, y)
      lastPoint = p
      if !down, button == .left, let pending = pendingPress {
        pendingPress = nil
        buttons.remove(button)
        Self.press(pending.element)
        return
      }
      if down {
        target = Self.window(of: pid, at: p) ?? fallbackTarget(geometry)
        clickGroup = Int64(Clock.now() & 0x7FFF_FFFF)
        if let target { makeKey(pid: pid, window: target.id) }
        // An app in the background takes a raw left click in a normal window as a first click (it only brings the
        // window forward), so anything pressable there is pressed instead; menus and popovers take raw clicks.
        // With modifier keys held the click stays raw: an Accessibility press has no event (`NSApp.currentEvent`
        // is nil in the app), so an ⌥-click would arrive as a plain one; a raw click carries the flags, and after
        // `makeKey` AppKit buttons and SwiftUI take it (`WindowTests.modifierKeysReachClicks`).
        let firstClick =
          NSRunningApplication(processIdentifier: pid)?.isActive == false
          && target.map { Self.level(of: $0.id) == 0 } ?? false
        if button == .left, clicks <= 1, modifiers.isEmpty,
          let element = Self.webElement(of: pid, at: p, orAnyWhere: firstClick)
        {
          pendingPress = (element, p, target)
          buttons.insert(button)
          return
        }
        // AppKit hit-tests a background window's mouse down where the last move put the pointer.
        postMouse(.mouseMoved, at: p, button: button, clicks: 0, pid: pid, window: target, subtype: 3)
        buttons.insert(button)
      } else {
        buttons.remove(button)
      }
      let type: CGEventType =
        switch (button, down) {
        case (.left, true): .leftMouseDown
        case (.left, false): .leftMouseUp
        case (.right, true): .rightMouseDown
        case (.right, false): .rightMouseUp
        case (.middle, true): .otherMouseDown
        case (.middle, false): .otherMouseUp
        }
      postMouse(type, at: p, button: button, clicks: max(clicks, 1), pid: pid, window: target, subtype: 3)
    case .scroll(let dx, let dy, let continuous, let phase):
      guard
        let e = CGEvent(
          scrollWheelEvent2Source: source, units: continuous ? .pixel : .line, wheelCount: 2,
          wheel1: Int32(dy.rounded()), wheel2: Int32(dx.rounded()), wheel3: 0)
      else { return }
      e.location = lastPoint
      if continuous { DisplayInjector.describe(e, dx: dx, dy: dy, phase: phase) }
      let window = target ?? fallbackTarget(geometry)
      RMPStampMouseEvent(e, pid, window?.id ?? 0, local(lastPoint, in: window), clickGroup, 0)
      RMPPostMouseEventToPid(pid, e)
    case .key(let usage, let down, let mods):
      guard let key = KeyCodes.macVirtualKeyByUsage[usage] else { return }
      if down, let window = (target ?? fallbackTarget(geometry))?.id { makeKey(pid: pid, window: window) }
      if let modifier = KeyCodes.modifier(forUsage: usage), modifier != .capsLock {
        if down { modifiers.insert(modifier) } else { modifiers.remove(modifier) }
      } else {
        modifiers = mods.subtracting(.capsLock).union(modifiers.intersection(.capsLock))
      }
      guard let e = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down) else { return }
      e.flags = DisplayInjector.flags(modifiers.union(mods.intersection(.capsLock)))
      postKey(e, pid: pid)
    case .text(let text):
      if let window = (target ?? fallbackTarget(geometry))?.id { makeKey(pid: pid, window: window) }
      let units = Array(text.utf16)
      for start in stride(from: 0, to: units.count, by: 16) {
        let chunk = Array(units[start..<min(start + 16, units.count)])
        for down in [true, false] {
          guard let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
          e.flags = []
          chunk.withUnsafeBufferPointer { e.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: $0.baseAddress) }
          postKey(e, pid: pid)
        }
      }
    }
  }

  private func postMouse(
    _ type: CGEventType, at p: CGPoint, button: MouseButton, clicks: UInt8, pid: Int32,
    window: (id: UInt32, frame: CGRect)?, subtype: Int64
  ) {
    guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: cgButton(button))
    else { return }
    e.setIntegerValueField(.mouseEventClickState, value: Int64(clicks))
    e.flags = DisplayInjector.flags(modifiers)
    RMPStampMouseEvent(e, pid, window?.id ?? 0, local(p, in: window), clickGroup, subtype)
    RMPPostMouseEventToPid(pid, e)
  }

  private func postKey(_ e: CGEvent, pid: Int32) {
    e.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(pid))
    RMPPostEventToPid(pid, e)
  }

  private func local(_ p: CGPoint, in window: (id: UInt32, frame: CGRect)?) -> CGPoint {
    guard let window else { return p }
    return CGPoint(x: p.x - window.frame.minX, y: p.y - window.frame.minY)
  }

  private func fallbackTarget(_ g: CaptureGeometry) -> (id: UInt32, frame: CGRect)? {
    guard let id = g.windowID else { return nil }
    return (id, Self.frame(of: id) ?? CGRect(x: g.x, y: g.y, width: g.width, height: g.height))
  }

  /// Hands key status to `window` inside its app once (again when another of its windows is clicked). Only a normal
  /// window: a click on a menu or popover (a window of a higher level) leaves the key window as it is, as a real click
  /// does, since the kit's menus close when the window they came from resigns key.
  private func makeKey(pid: Int32, window: UInt32) {
    if let current = keyWindow, current.pid == pid, current.window == window { return }
    guard Self.level(of: window) == 0 else { return }
    let currentKey = Self.focusedWindow(of: pid) ?? 0
    if currentKey != window {
      _ = RMPMakeKeyWindowWithoutActivating(pid, window, currentKey)
    }
    keyWindow = (pid, window)
  }

  private func point(_ g: CaptureGeometry, _ x: Float, _ y: Float) -> CGPoint {
    let p = g.point(x: x, y: y)
    return CGPoint(x: p.x, y: p.y)
  }

  private func cgButton(_ b: MouseButton) -> CGMouseButton {
    switch b {
    case .left: .left
    case .right: .right
    case .middle: .center
    }
  }

  static func window(of pid: Int32, at point: CGPoint) -> (id: UInt32, frame: CGRect)? {
    let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
      as? [[String: Any]] ?? []
    for entry in info {
      guard (entry[kCGWindowOwnerPID as String] as? Int32) == pid,
        let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
        let bounds = CGRect(dictionaryRepresentation: boundsDict), bounds.contains(point),
        let id = entry[kCGWindowNumber as String] as? UInt32
      else { continue }
      return (id, bounds)
    }
    return nil
  }

  /// A window's level (layer): 0 for normal windows, higher for menus, popovers and panels above them.
  static func level(of window: UInt32) -> Int? {
    let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], window) as? [[String: Any]] ?? []
    return info.first?[kCGWindowLayer as String] as? Int
  }

  static func frame(of window: UInt32) -> CGRect? {
    let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], window) as? [[String: Any]] ?? []
    guard let boundsDict = info.first?[kCGWindowBounds as String] as? NSDictionary else { return nil }
    return CGRect(dictionaryRepresentation: boundsDict)
  }

  /// The pressable element (a link, button, field, or anything the page made clickable) under `point`, when it's in
  /// a web page; nil elsewhere, where raw clicks work. With `orAnyWhere`, outside web pages too (the nearest pressable
  /// element in its window): a background app's SwiftUI and AppKit views ignore a raw first click as well.
  static func webElement(of pid: Int32, at point: CGPoint, orAnyWhere: Bool = false) -> AXUIElement? {
    let app = AXUIElementCreateApplication(pid)
    var hit: AXUIElement?
    // WebKit builds its accessibility tree when first asked, in the background: the first hit tests fail or find only
    // the empty page. Until an app has answered properly once, wake it and wait a little (about 0.2 s, once).
    let awake = awakeLock.withLock { awakeApps.contains(pid) }
    for attempt in 0..<(awake ? 1 : 4) {
      hit = nil
      if attempt > 0 { usleep(60_000) }
      guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success, let found = hit
      else {
        wake(pid)
        continue
      }
      if !awake, string(found, kAXRoleAttribute) == "AXWebArea" { continue }
      break
    }
    guard let hit else { return nil }
    awakeLock.withLock { _ = awakeApps.insert(pid) }
    var pressable: AXUIElement?
    var element: AXUIElement? = hit
    for _ in 0..<40 {
      guard let current = element else { break }
      let role = string(current, kAXRoleAttribute)
      if role == "AXWebArea" { return pressable }
      if role == "AXWindow" { break }
      if pressable == nil, isPressable(current, role: role) { pressable = current }
      element = parent(current)
    }
    return orAnyWhere ? pressable : nil
  }

  /// Apps whose accessibility tree has answered a hit test.
  private static let awakeLock = NSLock()
  nonisolated(unsafe) private static var awakeApps: Set<Int32> = []

  /// Asks for the app's windows, which makes WebKit start building its accessibility tree.
  static func wake(_ pid: Int32) {
    var windows: CFTypeRef?
    AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXWindowsAttribute as CFString, &windows)
  }

  private static func isPressable(_ element: AXUIElement, role: String?) -> Bool {
    if let role, editableRoles.contains(role) { return true }
    var names: CFArray?
    guard AXUIElementCopyActionNames(element, &names) == .success, let names = names as? [String] else { return false }
    return names.contains(kAXPressAction as String)
  }

  private static let editableRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]

  /// Clicks the element: a text field takes the focus (so typing goes there), anything else is pressed.
  static func press(_ element: AXUIElement) {
    if let role = string(element, kAXRoleAttribute), editableRoles.contains(role) {
      AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    } else {
      AXUIElementPerformAction(element, kAXPressAction as CFString)
    }
  }

  private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
    return value as? String
  }

  private static func parent(_ element: AXUIElement) -> AXUIElement? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &value) == .success, let value,
      CFGetTypeID(value) == AXUIElementGetTypeID()
    else { return nil }
    return (value as! AXUIElement)
  }

  /// Brings the window in front of the app's others and every other app's (Accessibility's raise).
  static func raise(_ window: UInt32, of pid: Int32) {
    let app = AXUIElementCreateApplication(pid)
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
      let windows = value as? [AXUIElement]
    else { return }
    for element in windows where RMPWindowIDOfElement(element) == window {
      AXUIElementPerformAction(element, kAXRaiseAction as CFString)
      return
    }
  }

  /// Whether the window is the topmost normal window on screen.
  static func isFrontmost(_ window: UInt32, of pid: Int32) -> Bool {
    let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
      as? [[String: Any]] ?? []
    let top = info.first { ($0[kCGWindowLayer as String] as? Int) == 0 }
    return (top?[kCGWindowNumber as String] as? UInt32) == window
  }

  static func focusedWindow(of pid: Int32) -> UInt32? {
    let app = AXUIElementCreateApplication(pid)
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &value) == .success, let value
    else { return nil }
    let id = RMPWindowIDOfElement(value as! AXUIElement)
    return id == 0 ? nil : id
  }
}

/// Picks the path per capture: a whole display gets the HID stream; a shared window gets background input, or the
/// HID stream once it's focused when `controlsLikeLocalMouse` is on (the host's default; a viewer may pick either for
/// its own session, `inject(_:into:likeLocalMouse:)`).
///
/// Background input reaches the window without disturbing whoever uses the Mac, but an inactive app treats every
/// click as a first click (web pages ignore it) and only the real pointer drives hover (posted moves don't, even
/// with the app active: `WindowTests`). So the local-mouse mode activates the window's app, brings the window to the
/// front, and then moves the Mac's pointer and clicks and types as someone at the Mac would.
public final class MacInputInjector: InputInjector, @unchecked Sendable {
  public let display = DisplayInjector()
  public let window = WindowInjector()
  public var controlsLikeLocalMouse = false
  private let lock = NSLock()
  private var lastFocus: (window: UInt32, at: UInt64)?

  public init() {}

  public func inject(_ event: InputEvent, into geometry: CaptureGeometry) {
    inject(event, into: geometry, likeLocalMouse: controlsLikeLocalMouse)
  }

  /// `likeLocalMouse` picks the path for a shared window: the Mac's pointer on the window brought forward, or the
  /// background.
  public func inject(_ event: InputEvent, into geometry: CaptureGeometry, likeLocalMouse: Bool) {
    guard let pid = geometry.processID else { return display.inject(event, into: geometry) }
    guard likeLocalMouse, let windowID = geometry.windowID else { return window.inject(event, into: geometry) }
    focus(windowID, of: pid)
    display.inject(event, into: geometry)
  }

  /// Whether the local mouse can be used: posting the Mac's own events takes Accessibility. `prompt` shows the
  /// system's request on the Mac when it isn't granted.
  public static func canControlLocalMouse(prompt: Bool) -> Bool { DisplayInjector.isTrusted(prompt: prompt) }

  /// Activates the app and raises the window when it isn't already in front (checked at most every half second).
  private func focus(_ windowID: UInt32, of pid: Int32) {
    let now = Clock.now()
    let check = lock.withLock { () -> Bool in
      if let last = lastFocus, last.window == windowID, now - last.at < 500_000 { return false }
      lastFocus = (windowID, now)
      return true
    }
    guard check else { return }
    let active = NSRunningApplication(processIdentifier: pid)?.isActive == true
    guard !active || !WindowInjector.isFrontmost(windowID, of: pid) else { return }
    _ = RMPActivateWithoutRaising(pid, windowID)
    WindowInjector.raise(windowID, of: pid)
    usleep(60_000)  // the window comes up before the event lands on it
  }
}
#endif
