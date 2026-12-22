import RemoteCore
import SwiftUI

/// The remote picture, taking the platform's raw input (mouse, trackpad, touch, keyboard) and sending it as
/// RemoteCore input events. SwiftUI gestures can't see what this needs (key positions, scroll phases, every
/// button), so the view is native on each platform.
struct RemoteVideoView {
  let presenter: FramePresenter
  let send: (InputEvent) -> Void
  /// Shows the on-screen keyboard (iPhone, iPad and Android).
  var showsKeyboard = false
  /// What fingers on the screen do (iPhone, iPad and Android; a real mouse or trackpad works the same in both).
  var touchMode = TouchMode.touch
  /// In touch mode, taps and drags use the right button.
  var usesRightButton = false
  /// The user put the on-screen keyboard away with the system's own button (Android).
  var keyboardHidden: () -> Void = {}
  /// The longest side, in pixels, of the screen the picture is on, when it's first known and each time it changes
  /// (iPhone, iPad and Android: an iPhone Duo's lit screen, an external display).
  var screenChanged: (Int) -> Void = { _ in }
}

/// How fingers on a touch screen control the host.
public enum TouchMode: String, Sendable, CaseIterable {
  /// The finger is the pointer: a tap clicks where it lands (left, or right when switched), a drag drags, two fingers
  /// scroll.
  case touch
  /// The screen is a trackpad with its own cursor, as on a Mac: one finger moves the cursor, a tap clicks, a
  /// two-finger tap right-clicks, two fingers scroll, tap-then-drag or three fingers drag. No pinch zoom (Fit and
  /// the zoom stay as they were).
  case trackpad
}

#if os(macOS)
import AppKit

extension RemoteVideoView: NSViewRepresentable {
  func makeNSView(context: Context) -> VideoInputView {
    let view = VideoInputView(presenter: presenter)
    view.send = send
    return view
  }

  func updateNSView(_ view: VideoInputView, context: Context) {
    view.send = send
  }
}

final class VideoInputView: NSView {
  let presenter: FramePresenter
  var send: (InputEvent) -> Void = { _ in }
  private var modifiers: KeyModifiers = []
  private static let invisibleCursor = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)), hotSpot: .zero)

  init(presenter: FramePresenter) {
    self.presenter = presenter
    super.init(frame: .zero)
    wantsLayer = true
    layer?.backgroundColor = NSColor.black.cgColor
    layer?.masksToBounds = true
    layer?.addSublayer(presenter.layer)
    // A new stream size moves the Metal layer to the video's new rectangle.
    presenter.onSizeChange = { [weak self] _ in
      DispatchQueue.main.async {
        guard let self else { return }
        self.needsLayout = true
        self.window?.invalidateCursorRects(for: self)
      }
    }
  }

  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override var acceptsFirstResponder: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func layout() {
    super.layout()
    presenter.layout(in: bounds, scale: window?.backingScaleFactor ?? 2)
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    needsLayout = true
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    window?.makeFirstResponder(self)
    window?.acceptsMouseMovedEvents = true
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    trackingAreas.forEach(removeTrackingArea)
    addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
  }

  // The host draws its cursor into the picture, so the local one hides over it.
  override func resetCursorRects() {
    addCursorRect(mapping.videoRect.intersection(bounds), cursor: Self.invisibleCursor)
  }

  private var mapping: VideoMapping { presenter.mapping(in: bounds) }

  /// A trackpad pinch zooms the picture around the pointer (the host sends just what's on screen); Option-scroll
  /// moves around while zoomed in.
  override func magnify(with event: NSEvent) {
    presenter.zoom(by: 1 + event.magnification, at: convert(event.locationInWindow, from: nil), in: bounds)
    needsLayout = true
    window?.invalidateCursorRects(for: self)
  }

  private func position(_ event: NSEvent) -> (Float, Float) {
    mapping.normalize(convert(event.locationInWindow, from: nil))
  }

  override func mouseMoved(with event: NSEvent) { move(event) }
  override func mouseDragged(with event: NSEvent) { move(event) }
  override func rightMouseDragged(with event: NSEvent) { move(event) }
  override func otherMouseDragged(with event: NSEvent) { move(event) }

  private func move(_ event: NSEvent) {
    let (x, y) = position(event)
    send(.pointerMove(x: x, y: y))
  }

  override func mouseDown(with event: NSEvent) {
    window?.makeFirstResponder(self)
    button(.left, down: true, event)
  }
  override func mouseUp(with event: NSEvent) { button(.left, down: false, event) }
  override func rightMouseDown(with event: NSEvent) { button(.right, down: true, event) }
  override func rightMouseUp(with event: NSEvent) { button(.right, down: false, event) }
  override func otherMouseDown(with event: NSEvent) { button(.middle, down: true, event) }
  override func otherMouseUp(with event: NSEvent) { button(.middle, down: false, event) }

  private func button(_ button: MouseButton, down: Bool, _ event: NSEvent) {
    let (x, y) = position(event)
    send(.pointerButton(button, down: down, x: x, y: y, clicks: UInt8(clamping: event.clickCount)))
  }

  override func scrollWheel(with event: NSEvent) {
    if event.modifierFlags.contains(.option), presenter.isZoomed {
      presenter.pan(by: CGSize(width: event.scrollingDeltaX, height: event.scrollingDeltaY), in: bounds)
      needsLayout = true
      return
    }
    send(
      .scroll(
        dx: Float(event.scrollingDeltaX), dy: Float(event.scrollingDeltaY),
        continuous: event.hasPreciseScrollingDeltas, phase: Self.phase(event)))
  }

  /// The trackpad's own gesture and momentum phases, so the host's apps glide and bounce as they do here.
  static func phase(_ event: NSEvent) -> RemoteCore.ScrollPhase {
    switch event.momentumPhase {
    case .began: return .momentumBegan
    case .changed: return .momentum
    case .ended, .cancelled: return .momentumEnded
    default: break
    }
    switch event.phase {
    case .began, .mayBegin: return .began
    case .changed, .stationary: return .changed
    case .ended: return .ended
    case .cancelled: return .cancelled
    default: return .none
    }
  }

  override func keyDown(with event: NSEvent) { key(event, down: true) }
  override func keyUp(with event: NSEvent) { key(event, down: false) }

  /// Shortcuts go to the host while the picture has focus, not to this app's menus.
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    guard window?.firstResponder === self else { return false }
    key(event, down: true)
    key(event, down: false)
    return true
  }

  override func flagsChanged(with event: NSEvent) {
    guard let usage = KeyCodes.usageByMacVirtualKey[event.keyCode],
      let modifier = KeyCodes.modifier(forUsage: usage)
    else { return }
    let now = Self.modifiers(event.modifierFlags)
    let down = now.contains(modifier)
    modifiers = now
    send(.key(usage: usage, down: down, modifiers: now))
  }

  private func key(_ event: NSEvent, down: Bool) {
    guard let usage = KeyCodes.usageByMacVirtualKey[event.keyCode] else { return }
    modifiers = Self.modifiers(event.modifierFlags)
    send(.key(usage: usage, down: down, modifiers: modifiers))
  }

  static func modifiers(_ flags: NSEvent.ModifierFlags) -> KeyModifiers {
    var m: KeyModifiers = []
    if flags.contains(.shift) { m.insert(.shift) }
    if flags.contains(.control) { m.insert(.control) }
    if flags.contains(.option) { m.insert(.option) }
    if flags.contains(.command) { m.insert(.command) }
    if flags.contains(.capsLock) { m.insert(.capsLock) }
    return m
  }
}

#elseif canImport(UIKit)
import UIKit

extension RemoteVideoView: UIViewRepresentable {
  func makeUIView(context: Context) -> VideoInputView {
    let view = VideoInputView(presenter: presenter)
    view.send = send
    view.screenChanged = screenChanged
    return view
  }

  func updateUIView(_ view: VideoInputView, context: Context) {
    view.send = send
    view.screenChanged = screenChanged
    view.setKeyboard(visible: showsKeyboard)
    view.mode = touchMode
    view.usesRightButton = usesRightButton
  }
}

/// Fingers follow the touch mode (Ideas/Remote Input.md); in touch mode a pinch zooms the picture. A real trackpad or
/// mouse moves the host's pointer to where it points, clicks with either button and scrolls; a hardware keyboard
/// sends key positions; the on-screen keyboard sends text.
final class VideoInputView: UIView {
  let presenter: FramePresenter
  var send: (InputEvent) -> Void = { _ in }
  var screenChanged: (Int) -> Void = { _ in }
  /// The screen's longest side last reported, in pixels.
  private var screenDimension = 0
  private var lastScroll: CGPoint = .zero
  private let keyboard = KeyboardProxy()

  var mode = TouchMode.touch {
    didSet {
      guard mode != oldValue else { return }
      if mode == .trackpad { cursor = centerOfView() }
      // Pinching to zoom is a touch-mode gesture: on the trackpad it fought with two-finger scrolling.
      pinch.isEnabled = mode == .touch
      pinching = false
      lastPinch = nil
      placeCursor()
    }
  }
  var usesRightButton = false

  /// Trackpad mode's cursor, in 0...1 of the whole source, drawn here so it moves without waiting for the host.
  private var cursor = CGPoint(x: 0.5, y: 0.5)
  private let cursorLayer = VideoInputView.makeCursorLayer()
  /// When the last one-finger tap ended (a drag starting soon after drags, as on a Mac trackpad), and whether a
  /// trackpad drag is holding the button.
  private var lastTap: Date = .distantPast
  private var trackpadDragging = false
  private let pinch = UIPinchGestureRecognizer()

  init(presenter: FramePresenter) {
    self.presenter = presenter
    super.init(frame: .zero)
    backgroundColor = .black
    clipsToBounds = true
    layer.addSublayer(presenter.layer)
    layer.addSublayer(cursorLayer)
    presenter.onSizeChange = { [weak self] _ in DispatchQueue.main.async { self?.setNeedsLayout() } }
    isMultipleTouchEnabled = true
    keyboard.owner = self
    addSubview(keyboard)

    // Fingers on the screen.
    let direct = [UITouch.TouchType.direct.rawValue as NSNumber]
    let fingerTap = UITapGestureRecognizer(target: self, action: #selector(fingerTapped(_:)))
    let fingerTwoTap = UITapGestureRecognizer(target: self, action: #selector(fingerTwoTapped(_:)))
    fingerTwoTap.numberOfTouchesRequired = 2
    let fingerPan = UIPanGestureRecognizer(target: self, action: #selector(fingerPanned(_:)))
    fingerPan.maximumNumberOfTouches = 1
    let fingerThreePan = UIPanGestureRecognizer(target: self, action: #selector(fingerThreePanned(_:)))
    fingerThreePan.minimumNumberOfTouches = 3
    fingerThreePan.maximumNumberOfTouches = 3
    for g in [fingerTap, fingerTwoTap, fingerPan, fingerThreePan] as [UIGestureRecognizer] { g.allowedTouchTypes = direct }
    fingerTap.require(toFail: fingerTwoTap)

    // A real trackpad or mouse.
    let indirect = [UITouch.TouchType.indirectPointer.rawValue as NSNumber]
    let pointerClick = UITapGestureRecognizer(target: self, action: #selector(pointerClicked(_:)))
    let secondaryClick = UITapGestureRecognizer(target: self, action: #selector(pointerRightClicked(_:)))
    secondaryClick.buttonMaskRequired = .secondary
    let pointerDrag = UIPanGestureRecognizer(target: self, action: #selector(pointerDragged(_:)))
    pointerDrag.maximumNumberOfTouches = 1
    for g in [pointerClick, secondaryClick, pointerDrag] as [UIGestureRecognizer] { g.allowedTouchTypes = indirect }
    let hover = UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:)))

    // Either: two fingers (or a trackpad's two-finger swipe) scroll, a pinch zooms the picture.
    let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrolled(_:)))
    scroll.minimumNumberOfTouches = 2
    scroll.maximumNumberOfTouches = 2
    scroll.allowedScrollTypesMask = .all
    pinch.addTarget(self, action: #selector(pinched(_:)))
    for g in [fingerTap, fingerTwoTap, fingerPan, fingerThreePan, pointerClick, secondaryClick, pointerDrag, hover, scroll, pinch]
      as [UIGestureRecognizer]
    {
      addGestureRecognizer(g)
    }
    pinch.delegate = self
    scroll.delegate = self
    placeCursor()
  }

  required init?(coder: NSCoder) { fatalError() }

  override func layoutSubviews() {
    super.layoutSubviews()
    presenter.layout(in: bounds, scale: window?.screen.nativeScale ?? traitCollection.displayScale)
    placeCursor()
    reportScreen()
  }

  /// The window's own screen, not `UIScreen.main`: on an iPhone Duo that stays the outer screen while the window is
  /// on the unfolded inner one. A fold or a move to another display resizes the window, which lays this view out.
  private func reportScreen() {
    guard let size = window?.windowScene?.screen.nativeBounds.size else { return }
    let dimension = Int(max(size.width, size.height))
    guard dimension > 0, dimension != screenDimension else { return }
    screenDimension = dimension
    screenChanged(dimension)
  }

  private var mapping: VideoMapping { presenter.mapping(in: bounds) }

  /// A pinch zooms the picture (the host then sends just what's on screen, at full detail) and moving the fingers
  /// while pinching moves around; two-finger scrolling still scrolls the host when no pinch is going on.
  private var pinching = false
  private var lastPinch: (scale: CGFloat, center: CGPoint)?

  @objc private func pinched(_ g: UIPinchGestureRecognizer) {
    let center = g.location(in: self)
    switch g.state {
    case .began:
      pinching = true
      lastPinch = (g.scale, center)
    case .changed:
      guard let last = lastPinch, g.numberOfTouches >= 2 else { return }
      presenter.pan(by: CGSize(width: center.x - last.center.x, height: center.y - last.center.y), in: bounds)
      presenter.zoom(by: g.scale / last.scale, at: center, in: bounds)
      lastPinch = (g.scale, center)
      setNeedsLayout()
    default:
      pinching = false
      lastPinch = nil
    }
  }

  private func position(_ g: UIGestureRecognizer) -> (Float, Float) { mapping.normalize(g.location(in: self)) }

  private func click(_ button: MouseButton, at p: (Float, Float)) {
    send(.pointerMove(x: p.0, y: p.1))
    send(.pointerButton(button, down: true, x: p.0, y: p.1, clicks: 1))
    send(.pointerButton(button, down: false, x: p.0, y: p.1, clicks: 1))
  }

  private var cursorPosition: (Float, Float) { (Float(cursor.x), Float(cursor.y)) }

  // MARK: Fingers

  @objc private func fingerTapped(_ g: UITapGestureRecognizer) {
    switch mode {
    case .touch: click(usesRightButton ? .right : .left, at: position(g))
    case .trackpad:
      click(.left, at: cursorPosition)
      lastTap = Date()
    }
  }

  @objc private func fingerTwoTapped(_ g: UITapGestureRecognizer) {
    click(.right, at: mode == .touch ? position(g) : cursorPosition)
  }

  @objc private func fingerPanned(_ g: UIPanGestureRecognizer) {
    switch mode {
    case .touch:
      // The finger drags what it touches, with the button the switch picks.
      let p = position(g)
      let button: MouseButton = usesRightButton ? .right : .left
      switch g.state {
      case .began:
        send(.pointerMove(x: p.0, y: p.1))
        send(.pointerButton(button, down: true, x: p.0, y: p.1, clicks: 1))
      case .changed:
        send(.pointerMove(x: p.0, y: p.1))
      case .ended, .cancelled, .failed:
        send(.pointerButton(button, down: false, x: p.0, y: p.1, clicks: 1))
      default:
        break
      }
    case .trackpad:
      // One finger moves the cursor; right after a tap it drags (tap, then touch and move, as on a Mac).
      if g.state == .began, Date().timeIntervalSince(lastTap) < 0.35 { beginTrackpadDrag() }
      trackpad(g)
    }
  }

  /// Three fingers drag in trackpad mode.
  @objc private func fingerThreePanned(_ g: UIPanGestureRecognizer) {
    guard mode == .trackpad else { return }
    if g.state == .began { beginTrackpadDrag() }
    trackpad(g)
  }

  private func beginTrackpadDrag() {
    trackpadDragging = true
    let p = cursorPosition
    send(.pointerButton(.left, down: true, x: p.0, y: p.1, clicks: 1))
  }

  /// Moves the cursor by the fingers' movement, faster the faster they move, and ends a drag with the gesture.
  private func trackpad(_ g: UIPanGestureRecognizer) {
    switch g.state {
    case .changed:
      let t = g.translation(in: self)
      g.setTranslation(.zero, in: self)
      let v = g.velocity(in: self)
      moveCursor(by: t, speed: hypot(v.x, v.y))
    case .ended, .cancelled, .failed:
      if trackpadDragging {
        trackpadDragging = false
        let p = cursorPosition
        send(.pointerButton(.left, down: false, x: p.0, y: p.1, clicks: 1))
      }
    default:
      break
    }
  }

  private func moveCursor(by delta: CGPoint, speed: CGFloat) {
    let map = mapping
    let base = map.baseRect
    guard base.width > 0, base.height > 0 else { return }
    let gain = 1.2 + min(speed / 600, 2.5)
    cursor.x = min(max(cursor.x + delta.x * gain / base.width * map.visible.width, 0), 1)
    cursor.y = min(max(cursor.y + delta.y * gain / base.height * map.visible.height, 0), 1)
    // Zoomed in, the picture follows the cursor to its edge.
    presenter.reveal(cursor)
    let p = cursorPosition
    send(.pointerMove(x: p.0, y: p.1))
    placeCursor()
    setNeedsLayout()
  }

  private func centerOfView() -> CGPoint {
    let v = mapping.visible
    return CGPoint(x: v.x + v.width / 2, y: v.y + v.height / 2)
  }

  private func placeCursor() {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    cursorLayer.isHidden = mode != .trackpad
    let r = mapping.rect(for: NormalizedRect(x: cursor.x, y: cursor.y, width: 0, height: 0))
    cursorLayer.position = r.origin
    CATransaction.commit()
  }

  /// An arrow like the system's: white with a dark outline, its tip at the layer's position.
  private static func makeCursorLayer() -> CAShapeLayer {
    let path = UIBezierPath()
    path.move(to: .zero)
    path.addLine(to: CGPoint(x: 0, y: 17))
    path.addLine(to: CGPoint(x: 4.2, y: 13.2))
    path.addLine(to: CGPoint(x: 7, y: 19.5))
    path.addLine(to: CGPoint(x: 9.6, y: 18.4))
    path.addLine(to: CGPoint(x: 6.9, y: 12.3))
    path.addLine(to: CGPoint(x: 12.4, y: 12.3))
    path.close()
    let layer = CAShapeLayer()
    layer.path = path.cgPath
    layer.fillColor = UIColor.white.cgColor
    layer.strokeColor = UIColor.black.cgColor
    layer.lineWidth = 1.2
    layer.lineJoin = .round
    layer.bounds = CGRect(x: 0, y: 0, width: 13, height: 20)
    layer.anchorPoint = .zero
    layer.zPosition = 10
    layer.shadowOpacity = 0.3
    layer.shadowRadius = 1.5
    layer.shadowOffset = CGSize(width: 0, height: 1)
    return layer
  }

  // MARK: A real trackpad or mouse

  @objc private func pointerClicked(_ g: UITapGestureRecognizer) { click(.left, at: position(g)) }

  @objc private func pointerRightClicked(_ g: UITapGestureRecognizer) { click(.right, at: position(g)) }

  @objc private func pointerDragged(_ g: UIPanGestureRecognizer) {
    let p = position(g)
    switch g.state {
    case .began:
      send(.pointerMove(x: p.0, y: p.1))
      send(.pointerButton(.left, down: true, x: p.0, y: p.1, clicks: 1))
    case .changed:
      send(.pointerMove(x: p.0, y: p.1))
    case .ended, .cancelled, .failed:
      send(.pointerButton(.left, down: false, x: p.0, y: p.1, clicks: 1))
    default:
      break
    }
  }

  /// Two-finger scrolling as a trackpad gesture (began, changed, ended), then a glide that slows down as a Mac
  /// trackpad's does, until it stops or fingers touch again.
  @objc private func scrolled(_ g: UIPanGestureRecognizer) {
    let t = g.translation(in: self)
    switch g.state {
    case .began:
      stopMomentum()
      lastScroll = t
      send(.scroll(dx: 0, dy: 0, continuous: true, phase: .began))
    case .changed:
      let dx = t.x - lastScroll.x
      let dy = t.y - lastScroll.y
      lastScroll = t
      if !pinching { send(.scroll(dx: Float(dx), dy: Float(dy), continuous: true, phase: .changed)) }
    case .ended:
      send(.scroll(dx: 0, dy: 0, continuous: true, phase: .ended))
      if !pinching { startMomentum(g.velocity(in: self)) }
    case .cancelled, .failed:
      send(.scroll(dx: 0, dy: 0, continuous: true, phase: .cancelled))
    default:
      break
    }
  }

  // MARK: Momentum

  private var momentum: (link: CADisplayLink, velocity: CGPoint, started: Bool)?

  private func startMomentum(_ velocity: CGPoint) {
    guard hypot(velocity.x, velocity.y) > 60 else { return }
    let link = CADisplayLink(target: self, selector: #selector(glide(_:)))
    link.add(to: .main, forMode: .common)
    momentum = (link, velocity, false)
  }

  /// Slows by UIScrollView's normal rate (0.998 a millisecond) and stops below 20 points a second.
  @objc private func glide(_ link: CADisplayLink) {
    guard var m = momentum else { return link.invalidate() }
    let dt = link.targetTimestamp - link.timestamp
    let decay = pow(0.998, dt * 1000)
    m.velocity = CGPoint(x: m.velocity.x * decay, y: m.velocity.y * decay)
    guard hypot(m.velocity.x, m.velocity.y) > 20 else { return stopMomentum() }
    send(
      .scroll(
        dx: Float(m.velocity.x * dt), dy: Float(m.velocity.y * dt), continuous: true,
        phase: m.started ? .momentum : .momentumBegan))
    m.started = true
    momentum = m
  }

  /// Ends a glide (it ran out, or fingers came down).
  private func stopMomentum() {
    guard let m = momentum else { return }
    m.link.invalidate()
    momentum = nil
    if m.started { send(.scroll(dx: 0, dy: 0, continuous: true, phase: .momentumEnded)) }
  }

  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
    stopMomentum()
    super.touchesBegan(touches, with: event)
  }

  @objc private func hovered(_ g: UIHoverGestureRecognizer) {
    guard g.state == .changed || g.state == .began else { return }
    let p = position(g)
    // The trackpad cursor follows a real pointer, so the two never disagree.
    cursor = mapping.sourcePoint(g.location(in: self))
    placeCursor()
    send(.pointerMove(x: p.0, y: p.1))
  }

  // MARK: Keyboard

  override var canBecomeFirstResponder: Bool { true }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    becomeFirstResponder()
    reportScreen()
  }

  override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
    if !forward(presses, down: true) { super.pressesBegan(presses, with: event) }
  }

  override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
    if !forward(presses, down: false) { super.pressesEnded(presses, with: event) }
  }

  override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
    if !forward(presses, down: false) { super.pressesCancelled(presses, with: event) }
  }

  func setKeyboard(visible: Bool) {
    if visible, !keyboard.isFirstResponder {
      keyboard.becomeFirstResponder()
    } else if !visible, keyboard.isFirstResponder {
      becomeFirstResponder()
    }
  }

  func forward(_ presses: Set<UIPress>, down: Bool) -> Bool {
    var handled = false
    for press in presses {
      guard let key = press.key else { continue }
      send(.key(usage: UInt16(key.keyCode.rawValue), down: down, modifiers: Self.modifiers(key.modifierFlags)))
      handled = true
    }
    return handled
  }

  static func modifiers(_ flags: UIKeyModifierFlags) -> KeyModifiers {
    var m: KeyModifiers = []
    if flags.contains(.shift) { m.insert(.shift) }
    if flags.contains(.control) { m.insert(.control) }
    if flags.contains(.alternate) { m.insert(.option) }
    if flags.contains(.command) { m.insert(.command) }
    if flags.contains(.alphaShift) { m.insert(.capsLock) }
    return m
  }

}

extension VideoInputView: UIGestureRecognizerDelegate {
  /// The pinch and the two-finger scroll both watch two fingers; the scroll stays quiet while a pinch is going on.
  func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
    (g is UIPinchGestureRecognizer && other is UIPanGestureRecognizer)
      || (g is UIPanGestureRecognizer && other is UIPinchGestureRecognizer)
  }
}

/// Takes the on-screen keyboard's text while it's shown. Only this view adopts UIKeyInput, so the keyboard doesn't
/// appear just because the picture has focus for hardware keys.
final class KeyboardProxy: UIView, UIKeyInput {
  weak var owner: VideoInputView?

  override var canBecomeFirstResponder: Bool { true }
  var hasText: Bool { true }

  func insertText(_ text: String) {
    guard let owner else { return }
    if text == "\n" {
      owner.send(.key(usage: 0x28, down: true, modifiers: []))
      owner.send(.key(usage: 0x28, down: false, modifiers: []))
    } else {
      owner.send(.text(text))
    }
  }

  func deleteBackward() {
    owner?.send(.key(usage: 0x2A, down: true, modifiers: []))
    owner?.send(.key(usage: 0x2A, down: false, modifiers: []))
  }

  // A hardware key while the on-screen keyboard is up still goes over as a key position.
  override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
    if owner?.forward(presses, down: true) != true { super.pressesBegan(presses, with: event) }
  }

  override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
    if owner?.forward(presses, down: false) != true { super.pressesEnded(presses, with: event) }
  }
}
#elseif !os(Android)  // AndroidVideoView.swift has Android's
#if os(Linux)
import RemoteLinux
#else
import RemoteWindows
#endif

// Linux and Windows (v57's SwiftUI on GTK and WinUI): the newest decoded picture drawn as an image, with the
// backend's raw input over it (`onGtkInput`, `onWinUIInput`: every button, the wheel, and keys while the picture has
// focus).
extension RemoteVideoView: View {
  var body: some View {
    DesktopVideoView(presenter: presenter, output: presenter.output, send: send)
  }
}

struct DesktopVideoView: View {
  let presenter: FramePresenter
  let output: VideoOutput
  let send: (InputEvent) -> Void
  @State private var keys = HeldKeys()

  /// Keys down on the host, released when the picture loses focus.
  final class HeldKeys {
    var usages: Set<UInt16> = []
    /// Windows: the last key down had no HID usage (a Unicode packet, an IME's result), so its character goes as text.
    var charsAsText = false
  }

  var body: some View {
    GeometryReader { proxy in
      let bounds = CGRect(origin: .zero, size: proxy.size)
      let map = presenter.mapping(in: bounds)
      let rect = map.rect(for: map.region)
      ZStack {
        Color.black
        // Read so a new picture or a zoom redraws.
        let _ = output.generation
        if let image = output.image {
          Image(decorative: image, scale: 1)
            .resizable()
            .frame(width: max(rect.width, 1), height: max(rect.height, 1))
            .position(x: rect.midX, y: rect.midY)
        }
      }
      .clipped()
      #if os(Linux)
      .onGtkInput { handle($0, mapping: map) }
      #else
      .onWinUIInput { handle($0, mapping: map) }
      #endif
    }
    .onAppear {
      let output = output
      presenter.onSizeChange = { _ in DispatchQueue.main.async { MainActor.assumeIsolated { output.generation &+= 1 } } }
    }
  }

  /// The backends' button numbers (GDK's on both).
  private static func button(_ number: Int) -> MouseButton? {
    switch number {
    case 1: .left
    case 2: .middle
    case 3: .right
    default: nil
    }
  }

  #if os(Linux)
  private func handle(_ event: GtkInputEvent, mapping: VideoMapping) -> Bool {
    let (x, y) = mapping.normalize(event.location)
    switch event.kind {
    case .motion:
      send(.pointerMove(x: x, y: y))
    case .buttonDown(let number, let clicks):
      guard let button = Self.button(number) else { return false }
      send(.pointerButton(button, down: true, x: x, y: y, clicks: UInt8(clamping: clicks)))
    case .buttonUp(let number):
      guard let button = Self.button(number) else { return false }
      send(.pointerButton(button, down: false, x: x, y: y, clicks: 1))
    case .scroll(let dx, let dy, _):
      // GTK's positive dy scrolls down; Remote's (a Mac's) moves the content down. A notch is a line.
      send(.scroll(dx: Float(-dx), dy: Float(-dy), continuous: false, phase: .none))
    case .keyDown(_, let keysym, _, let text):
      if let usage = LinuxViewerWindow.usage(forKeysym: keysym) {
        keys.usages.insert(usage)
        send(.key(usage: usage, down: true, modifiers: Self.modifiers(event.state)))
      } else if !text.isEmpty, !text.unicodeScalars.contains(where: { $0.value < 0x20 }) {
        // No key for it here (a dead key's result, a symbol only this layout has): the text.
        send(.text(text))
      } else {
        return false
      }
    case .keyUp(_, let keysym, _):
      guard let usage = LinuxViewerWindow.usage(forKeysym: keysym) else { return false }
      keys.usages.remove(usage)
      send(.key(usage: usage, down: false, modifiers: Self.modifiers(event.state)))
    case .focusLost:
      for usage in keys.usages { send(.key(usage: usage, down: false, modifiers: [])) }
      keys.usages.removeAll()
    }
    return true
  }

  /// GDK's modifier mask as Remote's: Ctrl goes as ⌘ and Super as Control, as in RemoteViewerLinux.
  private static func modifiers(_ state: UInt32) -> KeyModifiers {
    var modifiers: KeyModifiers = []
    if state & GtkInputEvent.shiftMask != 0 { modifiers.insert(.shift) }
    if state & GtkInputEvent.controlMask != 0 { modifiers.insert(.command) }
    if state & GtkInputEvent.altMask != 0 { modifiers.insert(.option) }
    if state & GtkInputEvent.superMask != 0 { modifiers.insert(.control) }
    if state & GtkInputEvent.lockMask != 0 { modifiers.insert(.capsLock) }
    return modifiers
  }
  #else
  private func handle(_ event: WinUIInputEvent, mapping: VideoMapping) -> Bool {
    let (x, y) = mapping.normalize(event.location)
    switch event.kind {
    case .motion:
      send(.pointerMove(x: x, y: y))
    case .buttonDown(let number, let clicks):
      guard let button = Self.button(number) else { return false }
      send(.pointerButton(button, down: true, x: x, y: y, clicks: UInt8(clamping: clicks)))
    case .buttonUp(let number):
      guard let button = Self.button(number) else { return false }
      send(.pointerButton(button, down: false, x: x, y: y, clicks: 1))
    case .scroll(let dx, let dy, let precise):
      // Positive dy scrolls down here; Remote's (a Mac's) moves the content down. A notch is a line, a precision
      // touchpad's step (a fraction of one) points, as RemoteViewerWindows sends them.
      let scale = precise ? 40.0 : 1
      send(.scroll(dx: Float(-dx * scale), dy: Float(-dy * scale), continuous: precise, phase: .none))
    case .keyDown(let virtualKey, let extended, _):
      guard let usage = ViewerWindow.usage(vk: virtualKey, extended: extended) else {
        // Its character follows (`.character`).
        keys.charsAsText = true
        return false
      }
      keys.charsAsText = false
      keys.usages.insert(usage)
      send(.key(usage: usage, down: true, modifiers: ViewerWindow.heldModifiers()))
    case .keyUp(let virtualKey, let extended):
      guard let usage = ViewerWindow.usage(vk: virtualKey, extended: extended) else { return false }
      keys.usages.remove(usage)
      send(.key(usage: usage, down: false, modifiers: ViewerWindow.heldModifiers()))
    case .character(let text):
      guard keys.charsAsText, !text.unicodeScalars.contains(where: { $0.value < 0x20 }) else { return false }
      send(.text(text))
    case .focusLost:
      for usage in keys.usages { send(.key(usage: usage, down: false, modifiers: [])) }
      keys.usages.removeAll()
    }
    return true
  }
  #endif
}
#endif
