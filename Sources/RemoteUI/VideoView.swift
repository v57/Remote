import RemoteCore
import SwiftUI

/// The remote picture, taking the platform's raw input (mouse, trackpad, touch, keyboard) and sending it as
/// RemoteCore input events. SwiftUI gestures can't see what this needs (key positions, scroll phases, every
/// button), so the view is native on each platform.
struct RemoteVideoView {
  let presenter: FramePresenter
  let send: (InputEvent) -> Void
  /// Shows the on-screen keyboard (iPhone and iPad).
  var showsKeyboard = false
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
        continuous: event.hasPreciseScrollingDeltas))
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

#else
import UIKit

extension RemoteVideoView: UIViewRepresentable {
  func makeUIView(context: Context) -> VideoInputView {
    let view = VideoInputView(presenter: presenter)
    view.send = send
    return view
  }

  func updateUIView(_ view: VideoInputView, context: Context) {
    view.send = send
    view.setKeyboard(visible: showsKeyboard)
  }
}

/// Touch mode (Ideas/Remote Input.md): a tap clicks where the finger is, a one-finger drag drags, a two-finger tap
/// right-clicks and a two-finger pan scrolls. A trackpad or mouse moves the pointer, clicks with either button and
/// scrolls; a hardware keyboard sends key positions; the on-screen keyboard sends text.
final class VideoInputView: UIView {
  let presenter: FramePresenter
  var send: (InputEvent) -> Void = { _ in }
  private var lastScroll: CGPoint = .zero
  private let keyboard = KeyboardProxy()

  init(presenter: FramePresenter) {
    self.presenter = presenter
    super.init(frame: .zero)
    backgroundColor = .black
    clipsToBounds = true
    layer.addSublayer(presenter.layer)
    presenter.onSizeChange = { [weak self] _ in DispatchQueue.main.async { self?.setNeedsLayout() } }
    isMultipleTouchEnabled = true
    keyboard.owner = self
    addSubview(keyboard)

    let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
    let secondaryClick = UITapGestureRecognizer(target: self, action: #selector(rightClicked(_:)))
    secondaryClick.buttonMaskRequired = .secondary
    let twoFingerTap = UITapGestureRecognizer(target: self, action: #selector(rightClicked(_:)))
    twoFingerTap.numberOfTouchesRequired = 2
    let drag = UIPanGestureRecognizer(target: self, action: #selector(dragged(_:)))
    drag.maximumNumberOfTouches = 1
    let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrolled(_:)))
    scroll.minimumNumberOfTouches = 2
    scroll.allowedScrollTypesMask = .all
    let hover = UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:)))
    let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
    for g in [tap, secondaryClick, twoFingerTap, drag, scroll, hover, pinch] as [UIGestureRecognizer] {
      addGestureRecognizer(g)
    }
    tap.require(toFail: twoFingerTap)
    pinch.delegate = self
    scroll.delegate = self
  }

  required init?(coder: NSCoder) { fatalError() }

  override func layoutSubviews() {
    super.layoutSubviews()
    presenter.layout(in: bounds, scale: window?.screen.nativeScale ?? traitCollection.displayScale)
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

  @objc private func tapped(_ g: UITapGestureRecognizer) {
    let (x, y) = position(g)
    send(.pointerMove(x: x, y: y))
    send(.pointerButton(.left, down: true, x: x, y: y, clicks: 1))
    send(.pointerButton(.left, down: false, x: x, y: y, clicks: 1))
  }

  @objc private func rightClicked(_ g: UITapGestureRecognizer) {
    let (x, y) = position(g)
    send(.pointerButton(.right, down: true, x: x, y: y, clicks: 1))
    send(.pointerButton(.right, down: false, x: x, y: y, clicks: 1))
  }

  @objc private func dragged(_ g: UIPanGestureRecognizer) {
    let (x, y) = position(g)
    switch g.state {
    case .began:
      send(.pointerMove(x: x, y: y))
      send(.pointerButton(.left, down: true, x: x, y: y, clicks: 1))
    case .changed:
      send(.pointerMove(x: x, y: y))
    case .ended, .cancelled, .failed:
      send(.pointerButton(.left, down: false, x: x, y: y, clicks: 1))
    default:
      break
    }
  }

  @objc private func scrolled(_ g: UIPanGestureRecognizer) {
    let t = g.translation(in: self)
    if g.state == .began { lastScroll = .zero }
    let dx = t.x - lastScroll.x
    let dy = t.y - lastScroll.y
    lastScroll = t
    if g.state == .changed, !pinching { send(.scroll(dx: Float(dx), dy: Float(dy), continuous: true)) }
  }

  @objc private func hovered(_ g: UIHoverGestureRecognizer) {
    guard g.state == .changed || g.state == .began else { return }
    let (x, y) = position(g)
    send(.pointerMove(x: x, y: y))
  }

  // MARK: Keyboard

  override var canBecomeFirstResponder: Bool { true }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    becomeFirstResponder()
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
#endif
