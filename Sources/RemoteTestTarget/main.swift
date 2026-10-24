// A window for testing background input and window capture without touching anyone's real apps. It logs every
// event it receives to the file named by its first argument, one line each, and repaints a counter.
#if os(macOS)
import AppKit

let logURL = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "/dev/null")
FileManager.default.createFile(atPath: logURL.path, contents: nil)
let log = try! FileHandle(forWritingTo: logURL)

func record(_ line: String) {
  log.write(Data((line + "\n").utf8))
}

final class TargetView: NSView {
  var counter = 0
  override var acceptsFirstResponder: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func mouseDown(with event: NSEvent) {
    let p = convert(event.locationInWindow, from: nil)
    record("down \(Int(p.x)) \(Int(bounds.height - p.y)) clicks=\(event.clickCount)")
  }
  override func mouseUp(with event: NSEvent) { record("up") }
  override func rightMouseDown(with event: NSEvent) { record("rightdown") }
  override func scrollWheel(with event: NSEvent) { record("scroll \(Int(event.scrollingDeltaY))") }
  override func keyDown(with event: NSEvent) { record("key \(event.characters ?? "")") }
  override func draw(_ dirtyRect: NSRect) {
    NSColor(calibratedHue: CGFloat(counter % 360) / 360, saturation: 0.5, brightness: 0.8, alpha: 1).setFill()
    bounds.fill()
    ("\(counter)" as NSString).draw(at: NSPoint(x: 20, y: 20), withAttributes: [.font: NSFont.systemFont(ofSize: 48)])
  }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let window = NSWindow(
  contentRect: NSRect(x: 80, y: 80, width: 640, height: 400), styleMask: [.titled, .closable, .miniaturizable, .resizable],
  backing: .buffered, defer: false)
window.title = "Remote Test Target"
let view = TargetView()
window.contentView = view
window.orderFront(nil)
record("ready \(window.windowNumber)")
Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { _ in
  view.counter += 1
  view.needsDisplay = true
}
NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { _ in
  record("becameKey")
}
NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
  record("activated")
}
app.run()
#else
print("macOS only")
#endif
