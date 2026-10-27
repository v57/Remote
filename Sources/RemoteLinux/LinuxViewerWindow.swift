#if os(Linux)
import CRemoteLinux
import Foundation
import RemoteCore

/// The Linux viewer's window (X11): draws the stream's pictures scaled to fit (letterboxed), and turns the mouse, the
/// wheel and the keyboard into Remote input for the host. Ctrl and Super swap places on the wire (Ctrl goes as ⌘), so
/// Ctrl+C copies on a Mac host, and a Linux or Windows host turns ⌘ back into Ctrl. Ctrl+Alt+Page Down and Page Up
/// switch between the windows the host lets this viewer pick (X has no menu bar of its own).
public final class LinuxViewerWindow: @unchecked Sendable {
  private var viewer: OpaquePointer?
  /// Input for the host.
  public var onInput: (@Sendable (InputEvent) -> Void)?
  public var onSelectWindow: (@Sendable (UInt32) -> Void)?
  public var onClose: (@Sendable () -> Void)?

  private let lock = NSLock()
  private var region = NormalizedRect.full
  private var windows: [WindowInfo] = []
  private var selected: UInt32?
  private var titleText = "Remote"
  /// Keys whose down went to the host, so their ups follow even if focus moves.
  private var keysDown: Set<UInt16> = []
  private var buttonsDown: Set<Int32> = []

  public init() {}

  public func open(title: String, width: Int = 1280, height: Int = 800) throws {
    titleText = title
    guard let viewer = rl_viewer_open(title, Int32(width), Int32(height)) else { throw LinuxError.display }
    self.viewer = viewer
  }

  // MARK: From the session (any thread)

  public func show(_ frame: VideoFrame) {
    guard let viewer, let picture = frame.image as? BGRAFrame else { return }
    lock.withLock { region = frame.region }
    picture.data.withUnsafeBytes { bytes in
      rl_viewer_present(viewer, bytes.bindMemory(to: UInt8.self).baseAddress, Int32(picture.width), Int32(picture.height))
    }
  }

  public func setWindows(_ list: [WindowInfo]) {
    lock.withLock { windows = list }
    for window in list {
      let label = window.app.isEmpty || window.title.hasPrefix(window.app) ? window.title : "\(window.app) — \(window.title)"
      print("Remote: window \(window.id) \(label)")
    }
  }

  public func setTitle(_ title: String, status: String = "") {
    guard let viewer else { return }
    let text = status.isEmpty ? title : "\(title) — \(status)"
    lock.withLock { titleText = title }
    rl_viewer_set_title(viewer, text)
  }

  // MARK: The event loop

  /// Handles the window's events on this thread until it closes.
  public func run() {
    guard let viewer else { return }
    var event = RLViewerEvent()
    while rl_viewer_next_event(viewer, &event) != 0 {
      switch event.type {
      case RLViewerEventMove:
        onInput?(.pointerMove(x: point(event).x, y: point(event).y))
      case RLViewerEventButton:
        button(event)
      case RLViewerEventKey:
        key(event)
      case RLViewerEventFocusLost:
        for usage in keysDown { onInput?(.key(usage: usage, down: false, modifiers: [])) }
        keysDown.removeAll()
      case RLViewerEventClose:
        onClose?()
        rl_viewer_close(viewer)
        self.viewer = nil
        return
      default:
        break
      }
    }
  }

  /// A picture point as a normalized point of the host's whole source (through the region the picture shows).
  private func point(_ event: RLViewerEvent) -> (x: Float, y: Float) {
    let region = lock.withLock { self.region }
    return (Float(region.x + Double(event.x) * region.width), Float(region.y + Double(event.y) * region.height))
  }

  private func button(_ event: RLViewerEvent) {
    let p = point(event)
    switch event.button {
    case 1, 2, 3:
      let button: MouseButton = event.button == 1 ? .left : event.button == 2 ? .middle : .right
      if event.down != 0 { buttonsDown.insert(event.button) } else { buttonsDown.remove(event.button) }
      // X makes no click counts; the host's own timing makes double clicks.
      onInput?(.pointerButton(button, down: event.down != 0, x: p.x, y: p.y, clicks: 1))
    case 4...7 where event.down != 0:
      // A wheel notch scrolls lines (positive y moves the content down, as on a Mac).
      let dy: Float = event.button == 4 ? 1 : event.button == 5 ? -1 : 0
      let dx: Float = event.button == 6 ? 1 : event.button == 7 ? -1 : 0
      onInput?(.scroll(dx: dx, dy: dy, continuous: false, phase: .none))
    default:
      break
    }
  }

  private func key(_ event: RLViewerEvent) {
    let down = event.down != 0
    let modifiers = Self.modifiers(event.modifiers)
    // Ctrl+Alt+Page Down/Up pick the next/previous host window.
    if down, event.modifiers & 2 != 0, event.modifiers & 4 != 0, event.keysym == 0xFF56 || event.keysym == 0xFF55 {
      return cycleWindows(by: event.keysym == 0xFF56 ? 1 : -1)
    }
    if let usage = Self.usages[event.keysym] {
      if down { keysDown.insert(usage) } else { keysDown.remove(usage) }
      onInput?(.key(usage: usage, down: down, modifiers: modifiers))
      return
    }
    // No HID usage (a dead key's result, an input method's text, a symbol only this layout has): send the text.
    let text = withUnsafeBytes(of: event.text) { bytes in
      String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }
    if down, !text.isEmpty { onInput?(.text(text)) }
  }

  private func cycleWindows(by step: Int) {
    let list = lock.withLock { windows }
    guard !list.isEmpty else { return }
    let current = list.firstIndex { $0.id == selected } ?? 0
    let next = list[(current + step + list.count) % list.count]
    selected = next.id
    onSelectWindow?(next.id)
  }

  /// X's modifier mask as Remote's, with Ctrl and Super swapped.
  private static func modifiers(_ mask: Int32) -> KeyModifiers {
    var modifiers: KeyModifiers = []
    if mask & 1 != 0 { modifiers.insert(.shift) }
    if mask & 2 != 0 { modifiers.insert(.command) }
    if mask & 4 != 0 { modifiers.insert(.option) }
    if mask & 8 != 0 { modifiers.insert(.control) }
    if mask & 16 != 0 { modifiers.insert(.capsLock) }
    return modifiers
  }

  /// The USB HID usage a viewer sends for an X keysym (the key's unshifted one), with Ctrl and Super swapped (Ctrl
  /// goes as ⌘); nil for keys without one, which go as their text.
  public static func usage(forKeysym keysym: UInt32) -> UInt16? { usages[keysym] }

  /// X keysyms (unshifted) as the USB HID usages viewers send, with Ctrl and Super swapped.
  static let usages: [UInt32: UInt16] = {
    var map: [UInt32: UInt16] = [:]
    for (usage, keysym) in X11InputInjector.keysyms { map[keysym] = usage }
    map[X11InputInjector.controlLeft] = 0xE3
    map[X11InputInjector.controlRight] = 0xE7
    map[X11InputInjector.superLeft] = 0xE0
    map[X11InputInjector.superRight] = 0xE4
    map[0xFE03] = 0xE6  // ISO_Level3_Shift (AltGr) as the right Option
    map[0xFF8D] = 0x58  // keypad Enter
    return map
  }()
}
#endif
