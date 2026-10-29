#if os(Windows)
import Foundation
import RemoteCore
import WinSDK

/// The Windows viewer's window: draws the stream's pictures scaled to fit (letterboxed), and turns the mouse, the
/// wheel and the keyboard into Remote input for the host. Ctrl and the Windows key swap places on the wire (Ctrl goes
/// as ⌘), so Ctrl+C copies on a Mac host, and a Windows host turns ⌘ back into Ctrl. A Windows menu lists the
/// windows the host lets this viewer pick.
public final class ViewerWindow: @unchecked Sendable {
  public private(set) var hwnd: HWND?
  /// Input for the host.
  public var onInput: (@Sendable (InputEvent) -> Void)?
  public var onSelectWindow: (@Sendable (UInt32) -> Void)?
  public var onClose: (@Sendable () -> Void)?

  private let lock = NSLock()
  private var picture: BGRAFrame?
  private var region = NormalizedRect.full
  private var windows: [WindowInfo] = []
  private var titleText = "Remote"
  private var statusText = ""
  private var windowsMenu: HMENU?
  private var buttonsDown = 0
  /// Keys whose down went to the host, so their ups follow even if focus moves.
  private var keysDown: Set<UInt16> = []
  /// The last key down had no HID usage (a Unicode packet, an IME's result): its character goes as text.
  private var charsAsText = false
  private var highSurrogate: UInt16?

  fileprivate static let newPicture = UINT(WM_APP + 1)
  fileprivate static let newWindows = UINT(WM_APP + 2)
  fileprivate static let newTitle = UINT(WM_APP + 3)
  private static let firstWindowCommand: UInt32 = 1000

  public init() {}

  /// Creates the window on this thread, which must then run `runMessageLoop()`.
  public func open(title: String, maximized: Bool = false) {
    titleText = title
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2)
    let className = Array("RemoteViewer".utf16) + [0]
    var windowClass = WNDCLASSEXW()
    windowClass.cbSize = UINT(MemoryLayout<WNDCLASSEXW>.size)
    windowClass.style = UINT(CS_DBLCLKS | CS_HREDRAW | CS_VREDRAW)
    windowClass.lpfnWndProc = viewerWindowProc
    windowClass.hInstance = GetModuleHandleW(nil)
    windowClass.hCursor = LoadCursorW(nil, UnsafePointer<WCHAR>(bitPattern: 32512))  // IDC_ARROW
    windowClass.hbrBackground = blackBrush()
    className.withUnsafeBufferPointer { pointer in
      windowClass.lpszClassName = pointer.baseAddress
      RegisterClassExW(&windowClass)
    }
    let menu = CreateMenu()
    windowsMenu = CreatePopupMenu()
    AppendMenuW(windowsMenu, UINT(MF_STRING | MF_GRAYED), 1, Array("No windows to pick".utf16) + [0])
    AppendMenuW(menu, UINT(MF_POPUP), UINT_PTR(UInt(bitPattern: windowsMenu)), Array("&Windows".utf16) + [0])
    ViewerWindow.current = self
    hwnd = className.withUnsafeBufferPointer { pointer in
      CreateWindowExW(
        0, pointer.baseAddress, Array(title.utf16) + [0], WS_OVERLAPPEDWINDOW | DWORD(WS_VISIBLE), CW_USEDEFAULT,
        CW_USEDEFAULT, 1280, 800, nil, menu, GetModuleHandleW(nil), nil)
    }
    ShowWindow(hwnd, maximized ? SW_MAXIMIZE : SW_SHOW)
  }

  public func runMessageLoop() {
    var message = MSG()
    while GetMessageW(&message, nil, 0, 0) {
      TranslateMessage(&message)
      DispatchMessageW(&message)
    }
  }

  // MARK: From the session (any thread)

  public func show(_ frame: VideoFrame) {
    guard let picture = frame.image as? BGRAFrame else { return }
    lock.withLock {
      self.picture = picture
      region = frame.region
    }
    PostMessageW(hwnd, Self.newPicture, 0, 0)
  }

  public func setWindows(_ list: [WindowInfo]) {
    lock.withLock { windows = list }
    PostMessageW(hwnd, Self.newWindows, 0, 0)
  }

  public func setTitle(_ title: String, status: String = "") {
    lock.withLock {
      titleText = title
      statusText = status
    }
    PostMessageW(hwnd, Self.newTitle, 0, 0)
  }

  // MARK: On the window's thread

  fileprivate func handle(_ message: UINT, _ wParam: WPARAM, _ lParam: LPARAM) -> LRESULT? {
    switch Int32(message) {
    case Int32(Self.newPicture):
      InvalidateRect(hwnd, nil, false)
    case Int32(Self.newWindows):
      rebuildWindowsMenu()
    case Int32(Self.newTitle):
      let (title, status) = lock.withLock { (titleText, statusText) }
      SetWindowTextW(hwnd, Array((status.isEmpty ? title : "\(title) — \(status)").utf16) + [0])
    case WM_PAINT:
      paint()
    case WM_ERASEBKGND:
      return 1
    case WM_MOUSEMOVE:
      if let p = point(lParam) { onInput?(.pointerMove(x: p.x, y: p.y)) }
    case WM_LBUTTONDOWN, WM_LBUTTONDBLCLK: button(.left, down: true, clicks: message == WM_LBUTTONDBLCLK ? 2 : 1, lParam)
    case WM_LBUTTONUP: button(.left, down: false, clicks: 1, lParam)
    case WM_RBUTTONDOWN, WM_RBUTTONDBLCLK: button(.right, down: true, clicks: 1, lParam)
    case WM_RBUTTONUP: button(.right, down: false, clicks: 1, lParam)
    case WM_MBUTTONDOWN: button(.middle, down: true, clicks: 1, lParam)
    case WM_MBUTTONUP: button(.middle, down: false, clicks: 1, lParam)
    case WM_MOUSEWHEEL, WM_MOUSEHWHEEL:
      let delta = Float(Int16(truncatingIfNeeded: (wParam >> 16) & 0xFFFF))
      let horizontal = message == WM_MOUSEHWHEEL
      // A notched wheel scrolls lines; a precision touchpad's small steps scroll points.
      let notched = Int(delta) % 120 == 0
      let amount = notched ? delta / 120 : delta / 3
      onInput?(
        .scroll(dx: horizontal ? -amount : 0, dy: horizontal ? 0 : amount, continuous: !notched, phase: .none))
    case WM_KEYDOWN, WM_SYSKEYDOWN, WM_KEYUP, WM_SYSKEYUP:
      let down = message == WM_KEYDOWN || message == WM_SYSKEYDOWN
      guard let usage = Self.usage(vk: Int32(wParam), extended: lParam & (1 << 24) != 0) else {
        if down { charsAsText = true }
        return nil  // TranslateMessage makes its WM_CHAR
      }
      if down { charsAsText = false }
      if down { keysDown.insert(usage) } else { keysDown.remove(usage) }
      onInput?(.key(usage: usage, down: down, modifiers: Self.heldModifiers()))
      return 0  // Alt and F10 would open the menu otherwise
    case WM_CHAR:
      guard charsAsText else { break }
      let unit = UInt16(truncatingIfNeeded: wParam)
      if UTF16.isLeadSurrogate(unit) {
        highSurrogate = unit
      } else {
        let units = highSurrogate.map { [$0, unit] } ?? [unit]
        highSurrogate = nil
        onInput?(.text(String(decoding: units, as: UTF16.self)))
      }
    case WM_KILLFOCUS:
      for usage in keysDown { onInput?(.key(usage: usage, down: false, modifiers: [])) }
      keysDown.removeAll()
    case WM_COMMAND:
      let id = UInt32(wParam & 0xFFFF)
      let list = lock.withLock { windows }
      if id >= Self.firstWindowCommand, Int(id - Self.firstWindowCommand) < list.count {
        onSelectWindow?(list[Int(id - Self.firstWindowCommand)].id)
      }
    case WM_CLOSE:
      onClose?()
      DestroyWindow(hwnd)
    case WM_DESTROY:
      PostQuitMessage(0)
    default:
      return nil
    }
    return 0
  }

  private func rebuildWindowsMenu() {
    guard let windowsMenu else { return }
    while GetMenuItemCount(windowsMenu) > 0 { DeleteMenu(windowsMenu, 0, UINT(MF_BYPOSITION)) }
    let list = lock.withLock { windows }
    if list.isEmpty {
      AppendMenuW(windowsMenu, UINT(MF_STRING | MF_GRAYED), 1, Array("No windows to pick".utf16) + [0])
    }
    for (i, window) in list.enumerated() {
      let label = window.app.isEmpty || window.title.hasPrefix(window.app) ? window.title : "\(window.app) — \(window.title)"
      AppendMenuW(windowsMenu, UINT(MF_STRING), UINT_PTR(Self.firstWindowCommand + UInt32(i)), Array(label.utf16) + [0])
    }
    DrawMenuBar(hwnd)
  }

  /// Where the picture sits in the client area: as large as fits, centered.
  private func pictureRect() -> RECT? {
    guard let picture = lock.withLock({ picture }) else { return nil }
    var client = RECT()
    GetClientRect(hwnd, &client)
    let cw = Double(client.right), ch = Double(client.bottom)
    guard cw > 0, ch > 0 else { return nil }
    let scale = min(cw / Double(picture.width), ch / Double(picture.height))
    let w = Double(picture.width) * scale, h = Double(picture.height) * scale
    let x = (cw - w) / 2, y = (ch - h) / 2
    return RECT(left: LONG(x), top: LONG(y), right: LONG(x + w), bottom: LONG(y + h))
  }

  private func paint() {
    var paint = PAINTSTRUCT()
    let dc = BeginPaint(hwnd, &paint)
    defer { EndPaint(hwnd, &paint) }
    var client = RECT()
    GetClientRect(hwnd, &client)
    guard let picture = lock.withLock({ picture }), let rect = pictureRect() else {
      FillRect(dc, &client, blackBrush())
      return
    }
    // The bars around the picture.
    let black = blackBrush()
    var bars = [
      RECT(left: 0, top: 0, right: client.right, bottom: rect.top),
      RECT(left: 0, top: rect.bottom, right: client.right, bottom: client.bottom),
      RECT(left: 0, top: rect.top, right: rect.left, bottom: rect.bottom),
      RECT(left: rect.right, top: rect.top, right: client.right, bottom: rect.bottom),
    ]
    for i in bars.indices { FillRect(dc, &bars[i], black) }
    var info = BITMAPINFO()
    info.bmiHeader.biSize = DWORD(MemoryLayout<BITMAPINFOHEADER>.size)
    info.bmiHeader.biWidth = LONG(picture.width)
    info.bmiHeader.biHeight = -LONG(picture.height)  // top-down
    info.bmiHeader.biPlanes = 1
    info.bmiHeader.biBitCount = 32
    info.bmiHeader.biCompression = DWORD(BI_RGB)
    SetStretchBltMode(dc, HALFTONE)
    SetBrushOrgEx(dc, 0, 0, nil)
    picture.data.withUnsafeBytes { bytes in
      _ = StretchDIBits(
        dc, rect.left, rect.top, rect.right - rect.left, rect.bottom - rect.top, 0, 0, Int32(picture.width),
        Int32(picture.height), bytes.baseAddress, &info, UINT(DIB_RGB_COLORS), SRCCOPY)
    }
  }

  /// A client point as a normalized point of the host's whole source (through the region the picture shows).
  private func point(_ lParam: LPARAM) -> (x: Float, y: Float)? {
    guard let rect = pictureRect() else { return nil }
    let px = Double(Int16(truncatingIfNeeded: lParam & 0xFFFF))
    let py = Double(Int16(truncatingIfNeeded: (lParam >> 16) & 0xFFFF))
    let nx = min(max((px - Double(rect.left)) / Double(max(rect.right - rect.left, 1)), 0), 1)
    let ny = min(max((py - Double(rect.top)) / Double(max(rect.bottom - rect.top, 1)), 0), 1)
    let region = lock.withLock { self.region }
    return (Float(region.x + nx * region.width), Float(region.y + ny * region.height))
  }

  private func button(_ button: MouseButton, down: Bool, clicks: UInt8, _ lParam: LPARAM) {
    guard let p = point(lParam) else { return }
    // Keep getting the mouse while a button is down, so a drag can leave the window.
    if down {
      if buttonsDown == 0 { SetCapture(hwnd) }
      buttonsDown += 1
    } else {
      buttonsDown = max(buttonsDown - 1, 0)
      if buttonsDown == 0 { ReleaseCapture() }
    }
    onInput?(.pointerButton(button, down: down, x: p.x, y: p.y, clicks: clicks))
  }

  /// The modifiers held now, as Remote's: Ctrl goes as ⌘ and the Windows key as Control.
  public static func heldModifiers() -> KeyModifiers {
    var modifiers: KeyModifiers = []
    func held(_ vk: Int32) -> Bool { GetKeyState(vk) < 0 }
    if held(VK_SHIFT) { modifiers.insert(.shift) }
    if held(VK_CONTROL) { modifiers.insert(.command) }
    if held(VK_LWIN) || held(VK_RWIN) { modifiers.insert(.control) }
    if held(VK_MENU) { modifiers.insert(.option) }
    if GetKeyState(VK_CAPITAL) & 1 != 0 { modifiers.insert(.capsLock) }
    return modifiers
  }

  /// A Windows virtual key as the USB HID usage viewers send, with Ctrl and the Windows key swapped.
  public static func usage(vk: Int32, extended: Bool) -> UInt16? {
    switch vk {
    case VK_SHIFT: return 0xE1
    case VK_CONTROL: return extended ? 0xE7 : 0xE3
    case VK_MENU: return extended ? 0xE6 : 0xE2
    case VK_LCONTROL: return 0xE3
    case VK_RCONTROL: return 0xE7
    case VK_LWIN: return 0xE0
    case VK_RWIN: return 0xE4
    case VK_RETURN where extended: return 0x58  // keypad Enter
    default: return keyUsages[vk]
    }
  }

  private static let keyUsages: [Int32: UInt16] = {
    var map: [Int32: UInt16] = [:]
    for (usage, vk) in WindowsInputInjector.virtualKeys { map[vk] = usage }
    return map
  }()

  nonisolated(unsafe) fileprivate static var current: ViewerWindow?
}

private func blackBrush() -> HBRUSH? {
  GetStockObject(BLACK_BRUSH).map { HBRUSH(OpaquePointer($0)) }
}

private let viewerWindowProc: WNDPROC = { hwnd, message, wParam, lParam in
  if let window = ViewerWindow.current, window.hwnd == hwnd || window.hwnd == nil,
    let result = window.handle(message, wParam, lParam)
  {
    return result
  }
  return DefWindowProcW(hwnd, message, wParam, lParam)
}
#endif
