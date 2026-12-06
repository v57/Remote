import UIKit
import XCTest

/// XCTest's own private pieces, which WebDriverAgent uses too: the accessibility timeout, and touches put straight
/// into the event synthesizer at screen points. A touch through `XCUICoordinate` first resolves its element, which
/// snapshots the whole app (SpringBoard's tree takes minutes when one of its remote processes, such as Siri, doesn't
/// answer); the synthesizer takes points alone. Each piece is looked up at run time, so a newer Xcode that renames
/// one falls back to the public API instead of crashing.
@MainActor
enum XCTPrivate {
  /// How long XCTest waits for an app's accessibility answer (60 s by default) before skipping that process.
  @discardableResult
  static func setAccessibilityTimeout(_ seconds: Double) -> Bool {
    let device = XCUIDevice.shared as NSObject
    let interfaceSelector = NSSelectorFromString("accessibilityInterface")
    guard device.responds(to: interfaceSelector),
      let client = device.perform(interfaceSelector)?.takeUnretainedValue() as? NSObject
    else { return false }
    let selector = NSSelectorFromString("_setAXTimeout:error:")
    guard client.responds(to: selector) else { return false }
    typealias Function = @convention(c) (AnyObject, Selector, Double, UnsafeMutablePointer<NSError?>?) -> Bool
    let function = unsafeBitCast(client.method(for: selector), to: Function.self)
    var error: NSError?
    return function(client, selector, seconds, &error)
  }

  /// One finger: down at the first point, through the rest at their offsets (seconds from the start), up at `up`.
  struct Touch {
    var down: CGPoint
    /// Seconds from the start of the gesture to this finger's touch down.
    var start: Double = 0
    var moves: [(point: CGPoint, at: Double)] = []
    var up: Double
  }

  static var available: Bool {
    NSClassFromString("XCPointerEventPath") != nil && NSClassFromString("XCSynthesizedEventRecord") != nil
      && (XCUIDevice.shared as NSObject).responds(to: NSSelectorFromString("eventSynthesizer"))
  }

  /// Plays the touches (several fingers at once, or one after another by their offsets). Points are the screen's,
  /// in the interface's orientation. Returns false when the private classes aren't there.
  static func perform(_ touches: [Touch], orientation: Int, name: String = "remote-cli") throws -> Bool {
    guard available, let pathClass = NSClassFromString("XCPointerEventPath") as? NSObject.Type,
      let recordClass = NSClassFromString("XCSynthesizedEventRecord") as? NSObject.Type
    else { return false }
    guard let record = make(recordClass) else { return false }
    typealias InitRecord = @convention(c) (AnyObject, Selector, NSString, Int) -> AnyObject
    let initRecord = NSSelectorFromString("initWithName:interfaceOrientation:")
    let record2 = unsafeBitCast(record.method(for: initRecord), to: InitRecord.self)(
      record, initRecord, name as NSString, orientation)
    typealias InitPath = @convention(c) (AnyObject, Selector, CGPoint, Double) -> AnyObject
    typealias Move = @convention(c) (AnyObject, Selector, CGPoint, Double) -> Void
    typealias Lift = @convention(c) (AnyObject, Selector, Double) -> Void
    typealias Add = @convention(c) (AnyObject, Selector, AnyObject) -> Void
    let initPath = NSSelectorFromString("initForTouchAtPoint:offset:")
    let move = NSSelectorFromString("moveToPoint:atOffset:")
    let lift = NSSelectorFromString("liftUpAtOffset:")
    let add = NSSelectorFromString("addPointerEventPath:")
    for touch in touches {
      guard let blank = make(pathClass) else { return false }
      let path = unsafeBitCast(blank.method(for: initPath), to: InitPath.self)(blank, initPath, touch.down, touch.start)
      for m in touch.moves {
        unsafeBitCast(path.method(for: move), to: Move.self)(path, move, m.point, m.at)
      }
      unsafeBitCast(path.method(for: lift), to: Lift.self)(path, lift, touch.up)
      unsafeBitCast(record2.method(for: add), to: Add.self)(record2, add, path)
    }
    return try synthesize(record2)
  }

  /// Plays a synthesized event record and waits for it (30 s at most). False when there's no synthesizer.
  private static func synthesize(_ record: AnyObject) throws -> Bool {
    let device = XCUIDevice.shared as NSObject
    guard let synthesizer = device.perform(NSSelectorFromString("eventSynthesizer"))?.takeUnretainedValue() as? NSObject
    else { return false }
    let synthesize = NSSelectorFromString("synthesizeEvent:completion:")
    guard synthesizer.responds(to: synthesize) else { return false }
    final class Result { var done = false; var error: NSError? }
    let result = Result()
    let completion: @convention(block) (Bool, NSError?) -> Void = { _, error in
      result.error = error
      result.done = true
    }
    typealias Synthesize = @convention(c) (AnyObject, Selector, AnyObject, AnyObject) -> Void
    unsafeBitCast(synthesizer.method(for: synthesize), to: Synthesize.self)(
      synthesizer, synthesize, record, completion as AnyObject)
    let deadline = Date().addingTimeInterval(30)
    while !result.done, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    if let error = result.error { throw AgentError("touch failed: \(error.localizedDescription)") }
    if !result.done { throw AgentError("touch timed out") }
    return true
  }

  /// Types `text` into whatever has the keyboard focus, through the event synthesizer (WebDriverAgent's way).
  /// `typeText` first waits for the app to go idle, which an app that keeps drawing never does (Shell's terminal,
  /// with its blinking cursor, held each command for about a minute). Returns false when the private classes or
  /// selectors aren't there.
  static func type(_ text: String, orientation: Int, speed: Int = 60) throws -> Bool {
    guard available, let pathClass = NSClassFromString("XCPointerEventPath") as? NSObject.Type,
      let recordClass = NSClassFromString("XCSynthesizedEventRecord") as? NSObject.Type,
      let blank = make(pathClass), let record = make(recordClass)
    else { return false }
    let initText = NSSelectorFromString("initForTextInput")
    let typeSelector = NSSelectorFromString("typeText:atOffset:typingSpeed:shouldRedact:")
    let initRecord = NSSelectorFromString("initWithName:interfaceOrientation:")
    guard blank.responds(to: initText), blank.responds(to: typeSelector) else { return false }
    typealias Init = @convention(c) (AnyObject, Selector) -> AnyObject
    typealias TypeText = @convention(c) (AnyObject, Selector, NSString, Double, UInt, Bool) -> Void
    typealias InitRecord = @convention(c) (AnyObject, Selector, NSString, Int) -> AnyObject
    typealias Add = @convention(c) (AnyObject, Selector, AnyObject) -> Void
    let path = unsafeBitCast(blank.method(for: initText), to: Init.self)(blank, initText)
    unsafeBitCast(path.method(for: typeSelector), to: TypeText.self)(
      path, typeSelector, text as NSString, 0, UInt(speed), false)
    let record2 = unsafeBitCast(record.method(for: initRecord), to: InitRecord.self)(
      record, initRecord, "remote-cli type" as NSString, orientation)
    let add = NSSelectorFromString("addPointerEventPath:")
    unsafeBitCast(record2.method(for: add), to: Add.self)(record2, add, path)
    return try synthesize(record2)
  }

  private static func make(_ type: NSObject.Type) -> NSObject? {
    (type as AnyObject).perform(NSSelectorFromString("alloc"))?.takeUnretainedValue() as? NSObject
  }

  /// The interface orientation the screen's points are in (UIInterfaceOrientation's raw value): the front app's,
  /// as XCTest knows it (WebDriverAgent asks the same), else from the device's.
  static func interfaceOrientation(of app: XCUIApplication? = nil) -> Int {
    let target = (app ?? XCUIApplication(bundleIdentifier: "com.apple.springboard")) as NSObject
    let selector = NSSelectorFromString("interfaceOrientation")
    if target.responds(to: selector) {
      typealias Getter = @convention(c) (AnyObject, Selector) -> Int
      let value = unsafeBitCast(target.method(for: selector), to: Getter.self)(target, selector)
      if (1...4).contains(value) { return value }
    }
    // The device turned left shows the interface turned right, and the other way round.
    switch XCUIDevice.shared.orientation {
    case .portraitUpsideDown: return UIInterfaceOrientation.portraitUpsideDown.rawValue
    case .landscapeLeft: return UIInterfaceOrientation.landscapeRight.rawValue
    case .landscapeRight: return UIInterfaceOrientation.landscapeLeft.rawValue
    default: return UIInterfaceOrientation.portrait.rawValue
    }
  }
}
