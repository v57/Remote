import Foundation

/// What fingers on a touch screen do, from their raw positions: taps with one or two fingers, a drag with one, scrolling
/// or a pinch with two, and a drag with three. For the platforms whose own recognizers a video view can't use; iPhone and
/// iPad have UIKit's. Points are the view's.
public struct TouchGestures: Sendable {
  public struct Finger: Sendable, Equatable {
    public var id: Int
    public var x: Double
    public var y: Double
    public init(id: Int, x: Double, y: Double) {
      self.id = id
      self.x = x
      self.y = y
    }
  }

  public struct Vector: Sendable, Equatable {
    public var x: Double
    public var y: Double
    public init(x: Double, y: Double) {
      self.x = x
      self.y = y
    }
    public var length: Double { (x * x + y * y).squareRoot() }
  }

  public enum Phase: Sendable, Equatable { case began, changed, ended, cancelled }

  public enum Action: Sendable, Equatable {
    /// The first finger came down.
    case touched
    case tap(fingers: Int, at: Vector)
    /// One or three fingers moving. `at` is where they are (where they came down, for `began`), `by` how far they moved
    /// since the action before, `speed` in points a second.
    case drag(fingers: Int, phase: Phase, at: Vector, by: Vector, speed: Double)
    /// Two fingers moving together. `velocity` is in points a second.
    case scroll(phase: Phase, by: Vector, velocity: Vector)
    /// Two fingers moving apart or together: the change of their distance since the action before, and their movement.
    case pinch(phase: Phase, scale: Double, center: Vector, by: Vector)
  }

  /// Off, two fingers always scroll.
  public var pinchEnabled = true

  /// How far a finger moves before it's more than a tap.
  static let slop = 10.0
  /// How far two fingers go before a scroll is told from a pinch when only one of them moves.
  static let undecided = 24.0
  /// The longest a tap lasts, in seconds.
  static let tapTime = 0.6
  /// The stretch of movement a velocity is taken from, in seconds.
  static let velocityTime = 0.1

  private enum State: Equatable {
    case idle
    /// Fingers are down and could still do anything.
    case pending
    case dragging(Int)
    case scrolling
    case pinching
    /// Nothing more until every finger is up.
    case finished
  }

  private var state = State.idle
  private var fingers: [Finger] = []
  /// Where each finger was when it (or the last one after it) came down.
  private var starts: [Int: Vector] = [:]
  private var startTime = 0.0
  private var mostFingers = 0
  private var canTap = true
  private var last = Vector(x: 0, y: 0)
  private var lastSpread = 1.0
  private var samples: [(time: Double, at: Vector)] = []

  public init() {}

  /// The fingers down now, at `time` in seconds. `cancelled`: the system took the touch, so nothing counts.
  public mutating func update(_ new: [Finger], time: Double, cancelled: Bool = false) -> [Action] {
    let previous = fingers
    var actions: [Action] = []
    if cancelled {
      if let end = end(.cancelled) { actions.append(end) }
      reset()
      return actions
    }
    if state == .idle {
      guard !new.isEmpty else { return [] }
      state = .pending
      startTime = time
      actions.append(.touched)
    }

    if Set(new.map(\.id)) != Set(previous.map(\.id)) {
      // Positions of the fingers still down may have moved in the same event; the change of fingers comes first.
      let landed = new.contains { finger in !previous.contains { $0.id == finger.id } }
      if let end = end(.ended) {
        actions.append(end)
        // Another finger turns a drag into something new; one lifted ends it all.
        state = landed ? .pending : .finished
        canTap = false
      }
      fingers = new
      if landed {
        mostFingers = max(mostFingers, new.count)
        starts = Dictionary(new.map { ($0.id, Vector(x: $0.x, y: $0.y)) }) { $1 }
        samples = []
      }
      if new.isEmpty {
        if state == .pending, canTap, mostFingers <= 2, time - startTime <= Self.tapTime {
          let count = Double(max(starts.count, 1))
          let sum = starts.values.reduce(Vector(x: 0, y: 0)) { Vector(x: $0.x + $1.x, y: $0.y + $1.y) }
          actions.append(.tap(fingers: mostFingers, at: Vector(x: sum.x / count, y: sum.y / count)))
        }
        reset()
      } else if !landed, state == .pending {
        // Lifting the fingers of a tap one by one still taps; moving the ones left does nothing.
        lifting = true
      }
      return actions
    }

    fingers = new
    guard !new.isEmpty else { return actions }
    let center = Self.center(new)
    let spread = Self.spread(new)
    if state == .pending { actions += decide(center: center, spread: spread, time: time) }
    switch state {
    case .idle, .pending, .finished:
      return actions
    case .dragging, .scrolling, .pinching:
      break
    }
    let by = Vector(x: center.x - last.x, y: center.y - last.y)
    let scale = spread / max(lastSpread, 1)
    guard by.length > 0 || scale != 1 else { return actions }
    samples.append((time, center))
    samples.removeAll { time - $0.time > Self.velocityTime }
    last = center
    lastSpread = spread
    switch state {
    case .dragging(let count):
      actions.append(.drag(fingers: count, phase: .changed, at: center, by: by, speed: velocity.length))
    case .scrolling:
      if by.length > 0 { actions.append(.scroll(phase: .changed, by: by, velocity: velocity)) }
    case .pinching:
      actions.append(.pinch(phase: .changed, scale: scale, center: center, by: by))
    default:
      break
    }
    return actions
  }

  private var lifting = false

  /// Whether the fingers moved far enough to be doing something, and what.
  private mutating func decide(center: Vector, spread: Double, time: Double) -> [Action] {
    let moves = fingers.map { finger -> Double in
      let start = starts[finger.id] ?? Vector(x: finger.x, y: finger.y)
      return Vector(x: finger.x - start.x, y: finger.y - start.y).length
    }
    guard let farthest = moves.max(), farthest > Self.slop else { return [] }
    canTap = false
    guard !lifting else {
      state = .finished
      return []
    }
    let startFingers = fingers.map { finger -> Finger in
      let start = starts[finger.id] ?? Vector(x: finger.x, y: finger.y)
      return Finger(id: finger.id, x: start.x, y: start.y)
    }
    let startCenter = Self.center(startFingers)
    last = startCenter
    lastSpread = Self.spread(startFingers)
    samples = [(time, startCenter)]
    let still = Vector(x: 0, y: 0)
    switch fingers.count {
    case 1, 3:
      state = .dragging(fingers.count)
      return [.drag(fingers: fingers.count, phase: .began, at: startCenter, by: still, speed: 0)]
    case 2:
      if pinchEnabled {
        // One finger ahead of the other looks like a pinch at first.
        if (moves.min() ?? 0) < 3, farthest < Self.undecided { return [] }
        let apart = abs(spread - lastSpread) / 2
        let together = Vector(x: center.x - startCenter.x, y: center.y - startCenter.y).length
        if apart >= together * 0.95 {
          state = .pinching
          return [.pinch(phase: .began, scale: 1, center: startCenter, by: still)]
        }
      }
      state = .scrolling
      return [.scroll(phase: .began, by: still, velocity: still)]
    default:
      state = .finished
      return []
    }
  }

  /// The end of what's going on, if anything is.
  private func end(_ phase: Phase) -> Action? {
    let still = Vector(x: 0, y: 0)
    return switch state {
    case .dragging(let count): .drag(fingers: count, phase: phase, at: last, by: still, speed: 0)
    case .scrolling: .scroll(phase: phase, by: still, velocity: phase == .ended ? velocity : still)
    case .pinching: .pinch(phase: phase, scale: 1, center: last, by: still)
    case .idle, .pending, .finished: nil
    }
  }

  private mutating func reset() {
    let pinchEnabled = pinchEnabled
    self = TouchGestures()
    self.pinchEnabled = pinchEnabled
  }

  /// Over the last tenth of a second.
  private var velocity: Vector {
    guard let first = samples.first, let last = samples.last, last.time - first.time > 0.001 else {
      return Vector(x: 0, y: 0)
    }
    let time = last.time - first.time
    return Vector(x: (last.at.x - first.at.x) / time, y: (last.at.y - first.at.y) / time)
  }

  private static func center(_ fingers: [Finger]) -> Vector {
    let count = Double(fingers.count)
    return Vector(x: fingers.reduce(0) { $0 + $1.x } / count, y: fingers.reduce(0) { $0 + $1.y } / count)
  }

  private static func spread(_ fingers: [Finger]) -> Double {
    guard fingers.count >= 2 else { return 1 }
    return Vector(x: fingers[0].x - fingers[1].x, y: fingers[0].y - fingers[1].y).length
  }
}
