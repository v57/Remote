#if os(Android)
import Foundation
import RemoteAndroid
import RemoteCore
import SwiftUI

// Android: the decoder draws into a native surface under SwiftUI's controls, and the surface's raw input (fingers, a mouse,
// a hardware and the on-screen keyboard) goes to the host as the iPhone and iPad's video view sends it.
extension RemoteVideoView: View {
  var body: some View { AndroidVideoView(options: self) }
}

struct AndroidVideoView: View {
  let options: RemoteVideoView
  @State private var input = VideoInput()
  @Environment(\.displayScale) private var displayScale

  var body: some View {
    GeometryReader { proxy in
      let bounds = CGRect(origin: .zero, size: proxy.size)
      ZStack(alignment: .topLeading) {
        Color.black
        AndroidSurfaceView(surface: options.presenter.surface)
        // Trackpad mode's cursor, drawn here so it moves without waiting for the host.
        if options.touchMode == .trackpad {
          let place = options.presenter.mapping(in: bounds).rect(
            for: NormalizedRect(x: input.cursor.x, y: input.cursor.y, width: 0, height: 0))
          CursorArrow()
            .fill(Color.white)
            .overlay { CursorArrow().stroke(Color.black, lineWidth: 1.2) }
            .frame(width: 13, height: 20)
            .offset(x: place.minX, y: place.minY)
            .allowsHitTesting(false)
        }
      }
      .clipped()
      .onAppear {
        input.connect(options)
        input.bounds = bounds
        options.screenChanged(Int(max(bounds.width, bounds.height) * displayScale))
      }
      .onChange(of: bounds) { _, new in
        input.bounds = new
        options.screenChanged(Int(max(new.width, new.height) * displayScale))
      }
    }
    .onChange(of: options.touchMode) { input.connect(options) }
    .onChange(of: options.usesRightButton) { input.connect(options) }
    .onChange(of: options.showsKeyboard) { _, shown in options.presenter.surface.showKeyboard(shown) }
    .onDisappear { input.disconnect() }
  }
}

/// An arrow like the Mac's, its tip at the top left corner.
private struct CursorArrow: Shape {
  func path(in rect: CGRect) -> Path {
    var path = Path()
    path.move(to: .zero)
    for (x, y) in [(0, 17), (4.2, 13.2), (7, 19.5), (9.6, 18.4), (6.9, 12.3), (12.4, 12.3)] {
      path.addLine(to: CGPoint(x: x, y: y))
    }
    path.closeSubpath()
    return path
  }
}

/// Turns the surface's raw input into the host's, as `VideoInputView` does with UIKit's gestures.
@Observable final class VideoInput {
  /// Trackpad mode's cursor, in 0...1 of the whole source.
  private(set) var cursor = CGPoint(x: 0.5, y: 0.5)
  @ObservationIgnored var bounds = CGRect.zero { didSet { if bounds != oldValue { place() } } }
  @ObservationIgnored private var presenter: FramePresenter?
  @ObservationIgnored private var send: (InputEvent) -> Void = { _ in }
  @ObservationIgnored private var keyboardHidden: () -> Void = {}
  @ObservationIgnored private var mode = TouchMode.touch
  @ObservationIgnored private var usesRightButton = false
  @ObservationIgnored private var gestures = TouchGestures()
  /// The button a finger's drag holds.
  @ObservationIgnored private var dragButton: MouseButton?
  /// When the last one-finger tap ended: in trackpad mode a drag starting soon after drags, as on a Mac trackpad.
  @ObservationIgnored private var lastTap = -Double.infinity
  /// Mouse buttons and keys down on the host, released when the view loses them.
  @ObservationIgnored private var buttonsDown: Set<Int> = []
  @ObservationIgnored private var keysDown: Set<UInt16> = []
  @ObservationIgnored private var momentum: Task<Void, Never>?
  @ObservationIgnored private var momentumSent = false

  private var mapping: VideoMapping { presenter?.mapping(in: bounds) ?? VideoMapping(bounds: bounds, sourceSize: .zero) }

  func connect(_ view: RemoteVideoView) {
    send = view.send
    keyboardHidden = view.keyboardHidden
    usesRightButton = view.usesRightButton
    if mode != view.touchMode {
      mode = view.touchMode
      // Pinching to zoom is a touch-mode gesture: on the trackpad it fought with two-finger scrolling.
      gestures.pinchEnabled = mode == .touch
      if mode == .trackpad {
        let visible = mapping.visible
        cursor = CGPoint(x: visible.x + visible.width / 2, y: visible.y + visible.height / 2)
      }
    }
    guard presenter !== view.presenter else { return }
    presenter = view.presenter
    view.presenter.surface.onEvent = { [weak self] in self?.handle($0) }
    view.presenter.onSizeChange = { [weak self] _ in
      DispatchQueue.main.async { MainActor.assumeIsolated { self?.place() } }
    }
    place()
  }

  func disconnect() {
    stopMomentum()
    release()
    presenter?.surface.onEvent = nil
    presenter = nil
  }

  private func place() {
    guard bounds.width > 0, bounds.height > 0 else { return }
    presenter?.layout(in: bounds)
  }

  private func handle(_ event: AndroidSurface.Event) {
    switch event {
    case .touches(let touches, let time, let cancelled):
      let fingers = touches.map { TouchGestures.Finger(id: $0.id, x: $0.location.x, y: $0.location.y) }
      for action in gestures.update(fingers, time: time, cancelled: cancelled) { act(action, time: time) }
    case .pointerMoved(let point):
      let p = mapping.normalize(point)
      // The trackpad cursor follows a real pointer, so the two never disagree.
      if mode == .trackpad { cursor = CGPoint(x: CGFloat(p.0), y: CGFloat(p.1)) }
      send(.pointerMove(x: p.0, y: p.1))
    case .pointerButton(let number, let down, let point, _):
      guard let button = Self.button(number) else { return }
      if down { buttonsDown.insert(number) } else { buttonsDown.remove(number) }
      let p = mapping.normalize(point)
      if down { send(.pointerMove(x: p.0, y: p.1)) }
      send(.pointerButton(button, down: down, x: p.0, y: p.1, clicks: 1))
    case .scroll(let dx, let dy, _):
      // A wheel's notch is a line; away from the user moves the content down, as on a Mac.
      send(.scroll(dx: Float(dx), dy: Float(dy), continuous: false, phase: .none))
    case .key(let code, let down, let modifiers, let text):
      if let usage = AndroidKeys.usage(keyCode: code) {
        if down { keysDown.insert(usage) } else { keysDown.remove(usage) }
        send(.key(usage: usage, down: down, modifiers: Self.modifiers(modifiers)))
      } else if down, !text.isEmpty {
        send(.text(text))
      }
    case .text(let text):
      send(.text(text))
    case .focusLost:
      release()
    case .keyboardHidden:
      keyboardHidden()
    }
  }

  /// Lets go of everything held on the host.
  private func release() {
    for usage in keysDown { send(.key(usage: usage, down: false, modifiers: [])) }
    keysDown.removeAll()
    let p = cursorPosition
    for number in buttonsDown {
      if let button = Self.button(number) { send(.pointerButton(button, down: false, x: p.0, y: p.1, clicks: 1)) }
    }
    buttonsDown.removeAll()
    if let dragButton { send(.pointerButton(dragButton, down: false, x: p.0, y: p.1, clicks: 1)) }
    dragButton = nil
  }

  // MARK: Fingers

  private var cursorPosition: (Float, Float) { (Float(cursor.x), Float(cursor.y)) }

  private func position(_ point: TouchGestures.Vector) -> (Float, Float) {
    mapping.normalize(CGPoint(x: point.x, y: point.y))
  }

  private func click(_ button: MouseButton, at p: (Float, Float)) {
    send(.pointerMove(x: p.0, y: p.1))
    send(.pointerButton(button, down: true, x: p.0, y: p.1, clicks: 1))
    send(.pointerButton(button, down: false, x: p.0, y: p.1, clicks: 1))
  }

  private func act(_ action: TouchGestures.Action, time: Double) {
    switch action {
    case .touched:
      stopMomentum()
    case .tap(let fingers, let point):
      let p = mode == .touch ? position(point) : cursorPosition
      if fingers == 2 {
        click(.right, at: p)
      } else {
        click(mode == .touch && usesRightButton ? .right : .left, at: p)
        lastTap = time
      }
    case .drag(let fingers, let phase, let point, let by, let speed):
      switch mode {
      case .touch: if fingers == 1 { drag(phase, at: position(point)) }
      case .trackpad: trackpad(fingers: fingers, phase, by: by, speed: speed, time: time)
      }
    case .scroll(let phase, let by, let velocity):
      let wire: RemoteCore.ScrollPhase =
        switch phase {
        case .began: .began
        case .changed: .changed
        case .ended: .ended
        case .cancelled: .cancelled
        }
      send(.scroll(dx: Float(by.x), dy: Float(by.y), continuous: true, phase: wire))
      if phase == .ended { startMomentum(velocity) }
    case .pinch(let phase, let scale, let center, let by):
      guard phase == .changed, let presenter else { return }
      presenter.pan(by: CGSize(width: by.x, height: by.y), in: bounds)
      presenter.zoom(by: scale, at: CGPoint(x: center.x, y: center.y), in: bounds)
    }
  }

  /// Touch mode: the finger drags what it touches, with the button the switch picks.
  private func drag(_ phase: TouchGestures.Phase, at p: (Float, Float)) {
    switch phase {
    case .began:
      let button: MouseButton = usesRightButton ? .right : .left
      dragButton = button
      send(.pointerMove(x: p.0, y: p.1))
      send(.pointerButton(button, down: true, x: p.0, y: p.1, clicks: 1))
    case .changed:
      send(.pointerMove(x: p.0, y: p.1))
    case .ended, .cancelled:
      if let dragButton { send(.pointerButton(dragButton, down: false, x: p.0, y: p.1, clicks: 1)) }
      dragButton = nil
    }
  }

  /// Trackpad mode: one finger moves the cursor; right after a tap, or with three fingers, it drags.
  private func trackpad(
    fingers: Int, _ phase: TouchGestures.Phase, by delta: TouchGestures.Vector, speed: Double, time: Double
  ) {
    let p = cursorPosition
    switch phase {
    case .began:
      guard fingers == 3 || time - lastTap < 0.35 else { return }
      dragButton = .left
      send(.pointerButton(.left, down: true, x: p.0, y: p.1, clicks: 1))
    case .changed:
      moveCursor(by: delta, speed: speed)
    case .ended, .cancelled:
      if let dragButton { send(.pointerButton(dragButton, down: false, x: p.0, y: p.1, clicks: 1)) }
      dragButton = nil
    }
  }

  /// Moves the cursor by the fingers' movement, faster the faster they move.
  private func moveCursor(by delta: TouchGestures.Vector, speed: Double) {
    let map = mapping
    let base = map.baseRect
    guard base.width > 0, base.height > 0 else { return }
    let gain = 1.2 + min(speed / 600, 2.5)
    cursor = CGPoint(
      x: min(max(cursor.x + delta.x * gain / base.width * map.visible.width, 0), 1),
      y: min(max(cursor.y + delta.y * gain / base.height * map.visible.height, 0), 1))
    // Zoomed in, the picture follows the cursor to its edge.
    presenter?.reveal(cursor)
    let p = cursorPosition
    send(.pointerMove(x: p.0, y: p.1))
  }

  // MARK: Momentum

  /// The glide after a scroll: slows by UIScrollView's normal rate (0.998 a millisecond), stops below 20 points a second.
  private func startMomentum(_ velocity: TouchGestures.Vector) {
    guard velocity.length > 60 else { return }
    momentumSent = false
    momentum = Task { [weak self] in
      var velocity = velocity
      var last = ContinuousClock.now
      while true {
        try? await Task.sleep(for: .milliseconds(8))
        guard !Task.isCancelled, let self else { return }
        let now = ContinuousClock.now
        let dt = Double((now - last).components.attoseconds) / 1e18 + Double((now - last).components.seconds)
        last = now
        let decay = pow(0.998, dt * 1000)
        velocity = TouchGestures.Vector(x: velocity.x * decay, y: velocity.y * decay)
        guard velocity.length > 20 else { return stopMomentum() }
        send(
          .scroll(
            dx: Float(velocity.x * dt), dy: Float(velocity.y * dt), continuous: true,
            phase: momentumSent ? .momentum : .momentumBegan))
        momentumSent = true
      }
    }
  }

  /// Ends a glide (it ran out, or fingers came down).
  private func stopMomentum() {
    guard let momentum else { return }
    momentum.cancel()
    self.momentum = nil
    if momentumSent { send(.scroll(dx: 0, dy: 0, continuous: true, phase: .momentumEnded)) }
  }

  // MARK: Buttons and keys

  /// `MotionEvent`'s button numbers.
  private static func button(_ number: Int) -> MouseButton? {
    switch number {
    case 1: .left
    case 2: .right
    case 4: .middle
    default: nil
    }
  }

  /// Ctrl goes as ⌘ and Meta as Control, as from Linux: shortcuts are where the user expects them.
  private static func modifiers(_ keys: AndroidSurface.KeyModifiers) -> RemoteCore.KeyModifiers {
    var modifiers: RemoteCore.KeyModifiers = []
    if keys.contains(.shift) { modifiers.insert(.shift) }
    if keys.contains(.control) { modifiers.insert(.command) }
    if keys.contains(.alt) { modifiers.insert(.option) }
    if keys.contains(.meta) { modifiers.insert(.control) }
    if keys.contains(.capsLock) { modifiers.insert(.capsLock) }
    return modifiers
  }
}
#endif
