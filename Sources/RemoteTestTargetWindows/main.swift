import Foundation
import WinSDK

/// A plain Win32 window for testing the Windows host's input: a multiline edit box that fills it, whose text goes
/// to a file on every change, and a log of the clicks and wheel turns it gets.
///
///     RemoteTestTargetWindows <log file> [title]
///
/// The log has one line per event ("text <utf-8 text with \n escaped>", "click <x> <y>", "wheel <delta>").

let arguments = CommandLine.arguments
let logPath = arguments.count > 1 ? arguments[1] : "C:\\dev\\remote-test-target.log"
let title = arguments.count > 2 ? arguments[2] : "Remote Test Target"
FileManager.default.createFile(atPath: logPath, contents: nil)
let log = FileHandle(forWritingAtPath: logPath)!

func write(_ line: String) {
  log.write(Data((line + "\n").utf8))
}

func wide(_ string: String) -> [WCHAR] { Array(string.utf16) + [0] }

nonisolated(unsafe) var edit: HWND?

let windowProc: WNDPROC = { hwnd, message, wParam, lParam in
  switch Int32(message) {
  case WM_CREATE:
    edit = CreateWindowExW(
      0, wide("EDIT"), nil,
      DWORD(WS_CHILD | WS_VISIBLE | WS_VSCROLL) | DWORD(ES_MULTILINE | ES_AUTOVSCROLL | ES_WANTRETURN), 0, 0, 0, 0, hwnd,
      nil, GetModuleHandleW(nil), nil)
    let font = CreateFontW(
      -20, 0, 0, 0, FW_NORMAL, 0, 0, 0, DWORD(DEFAULT_CHARSET), 0, 0, DWORD(CLEARTYPE_QUALITY), 0, wide("Segoe UI"))
    SendMessageW(edit, UINT(WM_SETFONT), WPARAM(UInt(bitPattern: Int(bitPattern: font))), 1)
    return 0
  case WM_SIZE:
    MoveWindow(edit, 0, 0, Int32(lParam & 0xFFFF), Int32((lParam >> 16) & 0xFFFF), true)
    return 0
  case WM_SETFOCUS:
    SetFocus(edit)
    return 0
  case WM_COMMAND:
    if Int32((wParam >> 16) & 0xFFFF) == EN_CHANGE {
      let length = GetWindowTextLengthW(edit)
      var buffer = [WCHAR](repeating: 0, count: Int(length) + 1)
      GetWindowTextW(edit, &buffer, length + 1)
      let text = String(decoding: buffer.prefix(Int(length)), as: UTF16.self)
      write("text " + text.replacingOccurrences(of: "\r\n", with: "\\n"))
    }
    return 0
  case WM_DESTROY:
    PostQuitMessage(0)
    return 0
  default:
    return DefWindowProcW(hwnd, message, wParam, lParam)
  }
}

/// Clicks and wheel turns on the edit box, seen before it handles them.
let hook = SetWindowsHookExW(
  WH_GETMESSAGE,
  { code, wParam, lParam in
    if code >= 0, let message = UnsafePointer<MSG>(bitPattern: Int(lParam))?.pointee, message.hwnd == edit {
      switch Int32(message.message) {
      case WM_LBUTTONDOWN, WM_RBUTTONDOWN:
        let x = Int16(truncatingIfNeeded: message.lParam & 0xFFFF)
        let y = Int16(truncatingIfNeeded: (message.lParam >> 16) & 0xFFFF)
        write("\(Int32(message.message) == WM_LBUTTONDOWN ? "click" : "rightclick") \(x) \(y)")
      case WM_MOUSEWHEEL:
        write("wheel \(Int16(truncatingIfNeeded: (message.wParam >> 16) & 0xFFFF))")
      default: break
      }
    }
    return CallNextHookEx(nil, code, wParam, lParam)
  }, nil, GetCurrentThreadId())
_ = hook

SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2)
let className = wide("RemoteTestTarget")
var windowClass = WNDCLASSEXW()
windowClass.cbSize = UINT(MemoryLayout<WNDCLASSEXW>.size)
windowClass.lpfnWndProc = windowProc
windowClass.hInstance = GetModuleHandleW(nil)
windowClass.hCursor = LoadCursorW(nil, UnsafePointer<WCHAR>(bitPattern: 32512))  // IDC_ARROW
windowClass.hbrBackground = HBRUSH(bitPattern: Int(COLOR_WINDOW + 1))
className.withUnsafeBufferPointer { windowClass.lpszClassName = $0.baseAddress }
RegisterClassExW(&windowClass)
let window = CreateWindowExW(
  0, className, wide(title), WS_OVERLAPPEDWINDOW | DWORD(WS_VISIBLE), 80, 80, 900, 600, nil, nil,
  GetModuleHandleW(nil), nil)
ShowWindow(window, SW_SHOW)
write("ready")

var message = MSG()
while GetMessageW(&message, nil, 0, 0) {
  TranslateMessage(&message)
  DispatchMessageW(&message)
}
