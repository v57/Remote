// A window for testing background input and window capture without touching anyone's real apps. It logs every
// event it receives to the file named by its first argument, one line each, and repaints a counter.
// `<log> text <file> [points per second]` shows the file instead, in small monospaced type at 1280×800 points,
// scrolling at that speed: text-heavy content, still or moving, to judge sharpness on a viewer.
// `<log> web` shows a web page whose button logs "web hover" and "web click", like a page in Safari.
// `<log> color RRGGBB [popup <seconds>]` fills the window with that colour and nothing else, for telling windows apart
// in a capture; with `popup`, a yellow borderless window (like a menu or popover) opens over its middle after that
// long, logging "popup".
// `<log> button` fills it with a push button that logs "button mods=…" with the modifier keys of the app's current
// event when pressed, as SwiftUI and ComponentKit read them (an ⌥-click).
#if os(macOS)
import AppKit
import WebKit

/// Passes the page's messages to the log.
final class WebLogger: NSObject, WKScriptMessageHandler {
  func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
    record("web \(message.body)")
  }
}
let webLogger = WebLogger()

let logURL = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "/dev/null")
FileManager.default.createFile(atPath: logURL.path, contents: nil)
let log = try! FileHandle(forWritingTo: logURL)

func record(_ line: String) {
  log.write(Data((line + "\n").utf8))
}

/// `mods=option,shift`, or `mods=` with none.
func mods(_ flags: NSEvent.ModifierFlags?) -> String {
  let names: [(NSEvent.ModifierFlags, String)] = [(.command, "cmd"), (.shift, "shift"), (.option, "option"), (.control, "control")]
  return "mods=" + names.filter { flags?.contains($0.0) == true }.map(\.1).joined(separator: ",")
}

/// The button mode's target.
final class ButtonLogger: NSObject {
  @objc func pressed(_ sender: Any?) { record("button \(mods(NSApp.currentEvent?.modifierFlags))") }
}
let buttonLogger = ButtonLogger()

final class TargetView: NSView {
  var counter = 0
  override var acceptsFirstResponder: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func mouseDown(with event: NSEvent) {
    let p = convert(event.locationInWindow, from: nil)
    record("down \(Int(p.x)) \(Int(bounds.height - p.y)) clicks=\(event.clickCount) \(mods(event.modifierFlags))")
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
let arguments = CommandLine.arguments
if arguments.count > 3, arguments[2] == "text" {
  window.setContentSize(NSSize(width: 1280, height: 800))
  let scroll = NSTextView.scrollableTextView()
  let text = scroll.documentView as! NSTextView
  text.isEditable = false
  text.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
  text.string = (try? String(contentsOfFile: arguments[3], encoding: .utf8)) ?? "No text at \(arguments[3])"
  window.contentView = scroll
  window.orderFront(nil)
  record("ready \(window.windowNumber)")
  let speed = arguments.count > 4 ? Double(arguments[4]) ?? 0 : 0
  if speed > 0 {
    Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { _ in
      let clip = scroll.contentView
      let end = max(text.frame.height - clip.bounds.height, 0)
      var y = clip.bounds.origin.y + speed / 60
      if y > end { y = 0 }
      clip.scroll(to: NSPoint(x: 0, y: y))
      scroll.reflectScrolledClipView(clip)
    }
  }
} else if arguments.count > 2, arguments[2] == "web" {
  let configuration = WKWebViewConfiguration()
  configuration.userContentController.add(webLogger, name: "log")
  let web = WKWebView(frame: .zero, configuration: configuration)
  web.loadHTMLString(
    """
    <html><body style="margin:0;background:#223;display:flex;align-items:center;justify-content:center;height:100vh">
    <button id="b" style="width:60vw;height:60vh;font-size:40px;background:#888">Button</button>
    <style>#b:hover{background:#4c8}</style>
    <script>
    const b = document.getElementById('b');
    const log = m => window.webkit.messageHandlers.log.postMessage(m);
    b.addEventListener('mouseenter', () => log('hover'));
    b.addEventListener('click', () => log('click'));
    log('loaded');
    </script></body></html>
    """, baseURL: nil)
  window.contentView = web
  window.orderFront(nil)
  record("ready \(window.windowNumber)")
} else if arguments.count > 2, arguments[2] == "button" {
  let button = NSButton(title: "Press", target: buttonLogger, action: #selector(ButtonLogger.pressed(_:)))
  button.bezelStyle = .regularSquare
  button.frame = NSRect(x: 0, y: 0, width: 640, height: 400)
  button.autoresizingMask = [.width, .height]
  let view = NSView()
  view.addSubview(button)
  window.contentView = view
  button.frame = view.bounds
  window.orderFront(nil)
  record("ready \(window.windowNumber)")
} else if arguments.count > 3, arguments[2] == "color", let rgb = UInt32(arguments[3], radix: 16) {
  let view = NSView()
  view.wantsLayer = true
  view.layer?.backgroundColor = CGColor(
    srgbRed: CGFloat(rgb >> 16 & 0xFF) / 255, green: CGFloat(rgb >> 8 & 0xFF) / 255, blue: CGFloat(rgb & 0xFF) / 255,
    alpha: 1)
  window.contentView = view
  window.orderFront(nil)
  record("ready \(window.windowNumber)")
  if arguments.count > 5, arguments[4] == "popup", let delay = Double(arguments[5]) {
    let popup = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
    popup.backgroundColor = NSColor(srgbRed: 0.95, green: 0.85, blue: 0.1, alpha: 1)
    popup.level = .popUpMenu
    Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { _ in
      let frame = window.frame
      popup.setFrame(NSRect(x: frame.midX - 100, y: frame.midY - 60, width: 200, height: 120), display: true)
      popup.orderFront(nil)
      record("popup")
    }
  }
} else {
  let view = TargetView()
  window.contentView = view
  window.orderFront(nil)
  record("ready \(window.windowNumber)")
  Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { _ in
    view.counter += 1
    view.needsDisplay = true
  }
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
