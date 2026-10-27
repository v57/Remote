#if os(Linux)
import CRemoteLinux
import Foundation
import RemoteCore

/// Input through XTest, as someone at the machine would type and click: a shared window comes to the front on a click
/// first. ⌘ on a Mac or iPad keyboard acts as Ctrl, so ⌘C copies.
public final class X11InputInjector: InputInjector, @unchecked Sendable {
  private let lock = NSLock()
  /// The injector's own connection to the X server (opened on first use).
  private var display: OpaquePointer?
  private var scrollRemainder = (x: 0.0, y: 0.0)
  public var commandIsControl = true

  public init() {}

  deinit { if let display { rl_display_close(display) } }

  public func inject(_ event: InputEvent, into geometry: CaptureGeometry) {
    lock.lock()
    defer { lock.unlock() }
    if display == nil { display = rl_display_open(nil) }
    guard let display else { return }
    switch event {
    case .pointerMove(let x, let y):
      move(display, geometry.point(x: x, y: y))
    case .pointerButton(let button, let down, let x, let y, _):
      if down, let id = geometry.windowID { rl_window_activate(display, UInt64(id)) }
      move(display, geometry.point(x: x, y: y))
      // X makes double clicks from timing, as Windows does.
      let number: Int32 =
        switch button {
        case .left: 1
        case .middle: 2
        case .right: 3
        }
      rl_pointer_button(display, number, down ? 1 : 0)
    case .scroll(let dx, let dy, let continuous, _):
      // A wheel click scrolls about three lines in GTK and Qt, some 40 points: continuous deltas (points) add up to
      // clicks, a mouse's lines go one click each.
      let factor = continuous ? 1.0 / 40 : 1
      scrollRemainder.y += Double(dy) * factor
      scrollRemainder.x += Double(dx) * factor
      let vertical = Int(scrollRemainder.y.rounded(.towardZero))
      let horizontal = Int(scrollRemainder.x.rounded(.towardZero))
      scrollRemainder.y -= Double(vertical)
      scrollRemainder.x -= Double(horizontal)
      // Buttons 4/5 scroll up/down, 6/7 left/right.
      for _ in 0..<abs(vertical) { click(display, vertical > 0 ? 4 : 5) }
      for _ in 0..<abs(horizontal) { click(display, horizontal > 0 ? 6 : 7) }
    case .key(let usage, let down, _):
      guard var keysym = Self.keysyms[usage] else { return }
      if commandIsControl, keysym == Self.superLeft { keysym = Self.controlLeft }
      if commandIsControl, keysym == Self.superRight { keysym = Self.controlRight }
      rl_key(display, keysym, down ? 1 : 0)
    case .text(let text):
      for scalar in text.precomposedStringWithCanonicalMapping.unicodeScalars {
        rl_type_character(display, scalar.value)
        usleep(Self.keyPace)
      }
    }
  }

  /// Microseconds after each typed character, so a busy app reads them in order; `REMOTE_KEY_PACE` (ms) overrides it.
  static let keyPace = UInt32(ProcessInfo.processInfo.environment["REMOTE_KEY_PACE"].flatMap { Int($0) } ?? 4) * 1000

  private func move(_ display: OpaquePointer, _ p: (x: Double, y: Double)) {
    rl_pointer_move(display, Int32(p.x.rounded()), Int32(p.y.rounded()))
  }

  private func click(_ display: OpaquePointer, _ button: Int32) {
    rl_pointer_button(display, button, 1)
    rl_pointer_button(display, button, 0)
  }

  static let controlLeft: UInt32 = 0xFFE3
  static let controlRight: UInt32 = 0xFFE4
  static let superLeft: UInt32 = 0xFFEB
  static let superRight: UInt32 = 0xFFEC

  /// USB HID usages (what viewers send) to X keysyms.
  static let keysyms: [UInt16: UInt32] = {
    var map: [UInt16: UInt32] = [:]
    for i in 0..<26 { map[UInt16(0x04 + i)] = UInt32(0x61 + i) }  // a–z
    for i in 0..<9 { map[UInt16(0x1E + i)] = UInt32(0x31 + i) }  // 1–9
    map[0x27] = 0x30  // 0
    for i in 0..<12 { map[UInt16(0x3A + i)] = 0xFFBE + UInt32(i) }  // F1–F12
    let named: [UInt16: UInt32] = [
      0x28: 0xFF0D, 0x29: 0xFF1B, 0x2A: 0xFF08, 0x2B: 0xFF09, 0x2C: 0x20, 0x2D: 0x2D, 0x2E: 0x3D, 0x2F: 0x5B,
      0x30: 0x5D, 0x31: 0x5C, 0x33: 0x3B, 0x34: 0x27, 0x35: 0x60, 0x36: 0x2C, 0x37: 0x2E, 0x38: 0x2F, 0x39: 0xFFE5,
      0x46: 0xFF61, 0x49: 0xFF63, 0x4A: 0xFF50, 0x4B: 0xFF55, 0x4C: 0xFFFF, 0x4D: 0xFF57, 0x4E: 0xFF56, 0x4F: 0xFF53,
      0x50: 0xFF51, 0x51: 0xFF54, 0x52: 0xFF52, 0x64: 0x3C, 0xE0: controlLeft, 0xE1: 0xFFE1, 0xE2: 0xFFE9,
      0xE3: superLeft, 0xE4: controlRight, 0xE5: 0xFFE2, 0xE6: 0xFFEA, 0xE7: superRight,
    ]
    map.merge(named) { $1 }
    return map
  }()
}
#endif
