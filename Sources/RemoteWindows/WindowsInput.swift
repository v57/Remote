#if os(Windows)
import Foundation
import RemoteCore
import WinSDK

/// Input through SendInput, as someone at the PC would type and click: a shared window comes to the front on a click
/// first (a Windows host is usually a PC nobody sits at, or a VM). ⌘ on a Mac or iPad keyboard acts as Ctrl, so
/// ⌘C copies.
public final class WindowsInputInjector: InputInjector, @unchecked Sendable {
  private let lock = NSLock()
  private var buttons: Set<MouseButton> = []
  private var scrollRemainder = (x: 0.0, y: 0.0)
  public var commandIsControl = true

  public init() {}

  public func inject(_ event: InputEvent, into geometry: CaptureGeometry) {
    lock.lock()
    defer { lock.unlock() }
    switch event {
    case .pointerMove(let x, let y):
      move(geometry.point(x: x, y: y))
    case .pointerButton(let button, let down, let x, let y, let clicks):
      let p = geometry.point(x: x, y: y)
      if down, let id = geometry.windowID { bringToFront(id) }
      move(p)
      let flags: Int32 =
        switch (button, down) {
        case (.left, true): MOUSEEVENTF_LEFTDOWN
        case (.left, false): MOUSEEVENTF_LEFTUP
        case (.right, true): MOUSEEVENTF_RIGHTDOWN
        case (.right, false): MOUSEEVENTF_RIGHTUP
        case (.middle, true): MOUSEEVENTF_MIDDLEDOWN
        case (.middle, false): MOUSEEVENTF_MIDDLEUP
        }
      if down { buttons.insert(button) } else { buttons.remove(button) }
      // Windows makes double clicks from timing; a second click inside the double-click time does it.
      _ = clicks
      mouse(DWORD(flags))
    case .scroll(let dx, let dy, let continuous, _):
      // Windows scrolls 3 lines per 120 units, about 48 points: points become units at 2.5 each.
      let factor = continuous ? 2.5 : 120
      scrollRemainder.y += Double(dy) * factor
      scrollRemainder.x -= Double(dx) * factor
      let vertical = Int32(scrollRemainder.y.rounded(.towardZero))
      let horizontal = Int32(scrollRemainder.x.rounded(.towardZero))
      scrollRemainder.y -= Double(vertical)
      scrollRemainder.x -= Double(horizontal)
      if vertical != 0 { mouse(DWORD(MOUSEEVENTF_WHEEL), data: vertical) }
      if horizontal != 0 { mouse(DWORD(MOUSEEVENTF_HWHEEL), data: horizontal) }
    case .key(let usage, let down, _):
      guard var vk = Self.virtualKeys[usage] else { return }
      if commandIsControl, vk == VK_LWIN { vk = VK_LCONTROL }
      if commandIsControl, vk == VK_RWIN { vk = VK_RCONTROL }
      key(WORD(vk), down: down)
    case .text(let text):
      type(text)
    }
  }

  /// Characters the target's keyboard layout has (without AltGr) go in as their keys, the rest as Unicode packets
  /// one at a time: an app resolves a packet's character when it reads the message, so a burst of packets reads
  /// as the last character over and over in a WinUI text box.
  private func type(_ text: String) {
    let layout = GetKeyboardLayout(GetWindowThreadProcessId(GetForegroundWindow(), nil))
    // Composed, so "Ü" is one character and not a U and a combining mark the app may drop.
    for unit in text.precomposedStringWithCanonicalMapping.utf16 {
      if unit == 0x0A || unit == 0x0D {
        key(WORD(VK_RETURN), down: true)
        key(WORD(VK_RETURN), down: false)
        continue
      }
      let scan = unit >= 0x20 ? VkKeyScanExW(WCHAR(unit), layout) : -1
      let shifts = Int(scan) >> 8 & 0xFF
      let viaKey =
        scan != -1 && shifts & ~1 == 0 && Self.keyTypes(unit, vk: UINT(scan & 0xFF), shift: shifts & 1 != 0, layout)
      if viaKey {
        let vk = WORD(scan & 0xFF)
        if shifts & 1 != 0 { key(WORD(VK_LSHIFT), down: true) }
        key(vk, down: true)
        key(vk, down: false)
        if shifts & 1 != 0 { key(WORD(VK_LSHIFT), down: false) }
        Sleep(Self.keyPace)
      } else {
        for down in [true, false] {
          var input = INPUT()
          input.type = DWORD(INPUT_KEYBOARD)
          input.ki = KEYBDINPUT(
            wVk: 0, wScan: unit, dwFlags: DWORD(KEYEVENTF_UNICODE) | (down ? 0 : DWORD(KEYEVENTF_KEYUP)), time: 0,
            dwExtraInfo: 0)
          SendInput(1, &input, Int32(MemoryLayout<INPUT>.size))
        }
        Sleep(Self.packetPace)
      }
    }
  }

  /// Milliseconds after each typed key and each Unicode packet, so a slow app (a WinUI text box in a VM) reads
  /// them in order; `REMOTE_KEY_PACE` and `REMOTE_PACKET_PACE` override them.
  static let keyPace = UInt32(ProcessInfo.processInfo.environment["REMOTE_KEY_PACE"].flatMap { Int($0) } ?? 10)
  static let packetPace = UInt32(ProcessInfo.processInfo.environment["REMOTE_PACKET_PACE"].flatMap { Int($0) } ?? 30)

  /// Whether the key VkKeyScanEx found types exactly this character (it offers the plain letter for an accented
  /// one that only a dead key makes).
  private static func keyTypes(_ unit: UInt16, vk: UINT, shift: Bool, _ layout: HKL?) -> Bool {
    var state = [UInt8](repeating: 0, count: 256)
    if shift { state[Int(VK_SHIFT)] = 0x80 }
    var out = [WCHAR](repeating: 0, count: 4)
    let count = ToUnicodeEx(vk, MapVirtualKeyExW(vk, UINT(MAPVK_VK_TO_VSC), layout), state, &out, 4, 0x4, layout)
    return count == 1 && out[0] == unit
  }

  private func move(_ p: (x: Double, y: Double)) {
    let left = Double(GetSystemMetrics(SM_XVIRTUALSCREEN))
    let top = Double(GetSystemMetrics(SM_YVIRTUALSCREEN))
    let width = Double(max(GetSystemMetrics(SM_CXVIRTUALSCREEN) - 1, 1))
    let height = Double(max(GetSystemMetrics(SM_CYVIRTUALSCREEN) - 1, 1))
    let nx = Int32(((p.x - left) / width * 65_535).rounded())
    let ny = Int32(((p.y - top) / height * 65_535).rounded())
    var input = INPUT()
    input.type = DWORD(INPUT_MOUSE)
    input.mi = MOUSEINPUT(
      dx: nx, dy: ny, mouseData: 0, dwFlags: DWORD(MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK),
      time: 0, dwExtraInfo: 0)
    SendInput(1, &input, Int32(MemoryLayout<INPUT>.size))
  }

  private func mouse(_ flags: DWORD, data: Int32 = 0) {
    var input = INPUT()
    input.type = DWORD(INPUT_MOUSE)
    input.mi = MOUSEINPUT(dx: 0, dy: 0, mouseData: DWORD(bitPattern: data), dwFlags: flags, time: 0, dwExtraInfo: 0)
    SendInput(1, &input, Int32(MemoryLayout<INPUT>.size))
  }

  private func key(_ vk: WORD, down: Bool) {
    var input = INPUT()
    input.type = DWORD(INPUT_KEYBOARD)
    let scan = WORD(MapVirtualKeyW(UINT(vk), UINT(MAPVK_VK_TO_VSC)))
    var flags: DWORD = down ? 0 : DWORD(KEYEVENTF_KEYUP)
    if Self.extendedKeys.contains(Int32(vk)) { flags |= DWORD(KEYEVENTF_EXTENDEDKEY) }
    input.ki = KEYBDINPUT(wVk: vk, wScan: scan, dwFlags: flags, time: 0, dwExtraInfo: 0)
    SendInput(1, &input, Int32(MemoryLayout<INPUT>.size))
  }

  /// Brings the shared window to the front. Windows lets only the foreground thread do that, so this thread joins
  /// the foreground window's input queue for the call (a tapped Alt, the usual trick, arrives after the switch and
  /// opens the app's key tips, which then eat the typing).
  private func bringToFront(_ id: UInt32) {
    guard let hwnd = WindowsWindows.window(id), GetForegroundWindow() != hwnd else { return }
    if IsIconic(hwnd) { ShowWindow(hwnd, SW_RESTORE) }
    let mine = GetCurrentThreadId()
    let foreground = GetWindowThreadProcessId(GetForegroundWindow(), nil)
    let attached = foreground != 0 && foreground != mine && AttachThreadInput(mine, foreground, true)
    BringWindowToTop(hwnd)
    SetForegroundWindow(hwnd)
    if attached { AttachThreadInput(mine, foreground, false) }
    // Give the switch a moment, so the click that follows lands in the window now on top.
    Sleep(30)
  }

  private static let extendedKeys: Set<Int32> = [
    VK_INSERT, VK_DELETE, VK_HOME, VK_END, VK_PRIOR, VK_NEXT, VK_LEFT, VK_RIGHT, VK_UP, VK_DOWN, VK_RCONTROL, VK_RMENU,
    VK_LWIN, VK_RWIN, VK_DIVIDE, VK_NUMLOCK,
  ]

  /// USB HID usages (what viewers send) to Windows virtual keys.
  static let virtualKeys: [UInt16: Int32] = {
    var map: [UInt16: Int32] = [:]
    for i in 0..<26 { map[UInt16(0x04 + i)] = Int32(0x41 + i) }  // a–z
    for i in 0..<9 { map[UInt16(0x1E + i)] = Int32(0x31 + i) }  // 1–9
    map[0x27] = 0x30  // 0
    for i in 0..<12 { map[UInt16(0x3A + i)] = VK_F1 + Int32(i) }  // F1–F12
    let named: [UInt16: Int32] = [
      0x28: VK_RETURN, 0x29: VK_ESCAPE, 0x2A: VK_BACK, 0x2B: VK_TAB, 0x2C: VK_SPACE, 0x2D: VK_OEM_MINUS,
      0x2E: VK_OEM_PLUS, 0x2F: VK_OEM_4, 0x30: VK_OEM_6, 0x31: VK_OEM_5, 0x33: VK_OEM_1, 0x34: VK_OEM_7,
      0x35: VK_OEM_3, 0x36: VK_OEM_COMMA, 0x37: VK_OEM_PERIOD, 0x38: VK_OEM_2, 0x39: VK_CAPITAL, 0x46: VK_SNAPSHOT,
      0x49: VK_INSERT, 0x4A: VK_HOME, 0x4B: VK_PRIOR, 0x4C: VK_DELETE, 0x4D: VK_END, 0x4E: VK_NEXT, 0x4F: VK_RIGHT,
      0x50: VK_LEFT, 0x51: VK_DOWN, 0x52: VK_UP, 0x64: VK_OEM_102, 0xE0: VK_LCONTROL, 0xE1: VK_LSHIFT,
      0xE2: VK_LMENU, 0xE3: VK_LWIN, 0xE4: VK_RCONTROL, 0xE5: VK_RSHIFT, 0xE6: VK_RMENU, 0xE7: VK_RWIN,
    ]
    map.merge(named) { $1 }
    return map
  }()
}
#endif
