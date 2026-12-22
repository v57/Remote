#if os(Android)
/// Android's key codes (`KeyEvent.KEYCODE_…`) as the USB HID usages viewers send, both position-based, with Ctrl and Meta
/// swapped (Ctrl goes as ⌘, as from the Linux viewer).
public enum AndroidKeys {
  /// Nil for a key without a usage: what it types goes as text.
  public static func usage(keyCode: Int) -> UInt16? {
    switch keyCode {
    case 29...54: UInt16(keyCode - 29 + 0x04)  // a–z
    case 8...16: UInt16(keyCode - 8 + 0x1E)  // 1–9
    case 131...142: UInt16(keyCode - 131 + 0x3A)  // F1–F12
    case 145...153: UInt16(keyCode - 145 + 0x59)  // keypad 1–9
    default: named[keyCode]
    }
  }

  private static let named: [Int: UInt16] = [
    7: 0x27, 66: 0x28, 111: 0x29, 67: 0x2A, 61: 0x2B, 62: 0x2C,  // 0 return escape delete tab space
    69: 0x2D, 70: 0x2E, 71: 0x2F, 72: 0x30, 73: 0x31, 74: 0x33, 75: 0x34, 68: 0x35,  // - = [ ] \ ; ' `
    55: 0x36, 56: 0x37, 76: 0x38, 115: 0x39,  // , . / capslock
    120: 0x46, 116: 0x47, 121: 0x48,  // print screen, scroll lock, pause
    124: 0x49, 122: 0x4A, 92: 0x4B, 112: 0x4C, 123: 0x4D, 93: 0x4E,  // insert home pageup fwddelete end pagedown
    22: 0x4F, 21: 0x50, 20: 0x51, 19: 0x52,  // right left down up
    143: 0x53, 154: 0x54, 155: 0x55, 156: 0x56, 157: 0x57, 160: 0x58, 144: 0x62, 158: 0x63, 161: 0x67,  // keypad
    113: 0xE3, 59: 0xE1, 57: 0xE2, 117: 0xE0,  // left ctrl (as ⌘) shift alt meta (as control)
    114: 0xE7, 60: 0xE5, 58: 0xE6, 118: 0xE4,  // right
  ]
}
#endif
