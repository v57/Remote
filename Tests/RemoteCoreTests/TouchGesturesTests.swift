import Testing

@testable import RemoteCore

struct TouchGesturesTests {
  typealias Finger = TouchGestures.Finger
  typealias Vector = TouchGestures.Vector

  /// Feeds steps 10 ms apart.
  private func run(_ steps: [[Finger]], pinch: Bool = true) -> [TouchGestures.Action] {
    var gestures = TouchGestures()
    gestures.pinchEnabled = pinch
    return steps.enumerated().flatMap { gestures.update($1, time: Double($0) * 0.01) }
  }

  private func f(_ id: Int, _ x: Double, _ y: Double) -> Finger { Finger(id: id, x: x, y: y) }

  @Test func tap() {
    #expect(run([[f(0, 50, 50)], [f(0, 53, 51)], []]) == [.touched, .tap(fingers: 1, at: Vector(x: 50, y: 50))])
  }

  @Test func twoFingerTapLandingAndLiftingOneByOne() {
    #expect(
      run([[f(0, 50, 50)], [f(0, 50, 50), f(1, 150, 50)], [f(1, 150, 50)], []])
        == [.touched, .tap(fingers: 2, at: Vector(x: 100, y: 50))])
  }

  @Test func longPressIsNoTap() {
    var gestures = TouchGestures()
    _ = gestures.update([f(0, 1, 1)], time: 0)
    #expect(gestures.update([], time: 2) == [])
  }

  @Test func dragStartsWhereTheFingerCameDown() {
    let actions = run([[f(0, 50, 50)], [f(0, 55, 50)], [f(0, 70, 50)], [f(0, 80, 50)], []])
    #expect(actions.count == 5)
    #expect(actions[1] == .drag(fingers: 1, phase: .began, at: Vector(x: 50, y: 50), by: Vector(x: 0, y: 0), speed: 0))
    guard case .drag(1, .changed, let at, let by, _) = actions[2] else { Issue.record("\(actions[2])"); return }
    #expect(at == Vector(x: 70, y: 50) && by == Vector(x: 20, y: 0))
    #expect(actions[4] == .drag(fingers: 1, phase: .ended, at: Vector(x: 80, y: 50), by: Vector(x: 0, y: 0), speed: 0))
  }

  @Test func twoFingersScrollWithVelocity() {
    let steps = (0...8).map { i in [f(0, 50, 50 + Double(i) * 10), f(1, 150, 50 + Double(i) * 10)] } + [[f(1, 150, 130)], []]
    let actions = run(steps)
    #expect(actions[1] == .scroll(phase: .began, by: Vector(x: 0, y: 0), velocity: Vector(x: 0, y: 0)))
    let moved = actions.reduce(0.0) { if case .scroll(.changed, let by, _) = $1 { $0 + by.y } else { $0 } }
    #expect(moved == 80)
    guard case .scroll(.ended, _, let velocity) = actions.last else { Issue.record("\(actions)"); return }
    #expect(velocity.y > 900)
  }

  @Test func pinchScalesByTheDistance() {
    let steps = (0...5).map { i in [f(0, 100 - Double(i) * 10, 50), f(1, 200 + Double(i) * 10, 50)] } + [[]]
    let actions = run(steps)
    let scale = actions.reduce(1.0) { if case .pinch(.changed, let scale, _, _) = $1 { $0 * scale } else { $0 } }
    #expect(abs(scale - 2) < 0.001)
    #expect(actions.contains { if case .pinch(.ended, _, _, _) = $0 { true } else { false } })
    // The same fingers scroll where there's no zoom.
    #expect(!run(steps, pinch: false).contains { if case .pinch = $0 { true } else { false } })
  }

  @Test func oneFingerAheadStillScrolls() {
    let actions = run([
      [f(0, 50, 50), f(1, 50, 150)], [f(0, 50, 64), f(1, 50, 150)], [f(0, 50, 80), f(1, 50, 172)], [],
    ])
    #expect(actions.contains { if case .scroll(.began, _, _) = $0 { true } else { false } })
  }

  @Test func threeFingersDrag() {
    let actions = run([
      [f(0, 0, 0), f(1, 50, 0), f(2, 100, 0)], [f(0, 0, 20), f(1, 50, 20), f(2, 100, 20)], [f(0, 0, 20)], [],
    ])
    #expect(actions.filter { if case .drag(3, _, _, _, _) = $0 { true } else { false } }.count == 3)
  }

  @Test func aSecondFingerEndsTheDrag() {
    let actions = run([[f(0, 0, 0)], [f(0, 20, 0)], [f(0, 20, 0), f(1, 90, 0)], []])
    #expect(actions.last == .drag(fingers: 1, phase: .ended, at: Vector(x: 20, y: 0), by: Vector(x: 0, y: 0), speed: 0))
  }

  @Test func cancelledTouchReleases() {
    var gestures = TouchGestures()
    _ = gestures.update([f(0, 0, 0)], time: 0)
    _ = gestures.update([f(0, 20, 0)], time: 0.01)
    let actions = gestures.update([], time: 0.02, cancelled: true)
    #expect(actions == [.drag(fingers: 1, phase: .cancelled, at: Vector(x: 20, y: 0), by: Vector(x: 0, y: 0), speed: 0)])
    #expect(gestures.update([f(3, 5, 5)], time: 1) == [.touched])
  }
}
