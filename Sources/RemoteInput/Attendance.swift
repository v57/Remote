#if os(macOS)
import CoreGraphics

/// Whether someone is at this Mac, for grants that work only then: it's on the console, unlocked, and its real
/// keyboard, pointer or trackpad moved in the last five minutes (a remote viewer's input doesn't count).
public enum MacAttendance {
  public static var someoneIsHere: Bool {
    guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
      session[kCGSessionOnConsoleKey as String] as? Bool == true,
      session["CGSSessionScreenIsLocked"] as? Bool != true
    else { return false }
    let anyInput = CGEventType(rawValue: ~0)!
    return CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: anyInput) < 300
  }
}
#endif
