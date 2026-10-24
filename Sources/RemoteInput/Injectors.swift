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
    case .scroll(let dx, let dy, let continuous):
      let e = CGEvent(
        scrollWheelEvent2Source: source, units: continuous ? .pixel : .line, wheelCount: 2,
        wheel1: Int32(-dy.rounded()), wheel2: Int32(-dx.rounded()), wheel3: 0)
      e?.location = lastPoint
      if continuous { e?.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1) }
      post(e)
    case .key(let usage, let down, let mods):
      guard let key = KeyCodes.macVirtualKeyByUsage[usage] else { return }
      if let modifier = KeyCodes.modifier(forUsage: usage), modifier != .capsLock {
        if down { modifiers.insert(modifier) } else { modifiers.remove(modifier) }
      } else {
        modifiers = mods.subtracting(.capsLock).union(modifiers.intersection(.capsLock))
      }
      let e = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down)
      e?.flags = flags(modifiers.union(mods.intersection(.capsLock)))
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

  private func flags(_ m: KeyModifiers) -> CGEventFlags {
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
