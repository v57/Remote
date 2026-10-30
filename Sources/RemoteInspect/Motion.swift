import Foundation

/// How the moving part of a capture moved: its progress over time, from the frame before to the settled one, and
/// the named curve closest to it. That's the number an agent changes in code (`.easeInOut(duration: 0.3)`,
/// `.spring(response: 0.35, dampingFraction: 0.8)`).
public struct Motion: Sendable {
  public struct Sample: Sendable, Equatable {
    /// Microseconds from t0.
    public var time: Int64
    /// 0 at the start, 1 at the end; beyond 1 when it overshoots.
    public var progress: Double
  }

  public enum Kind: Sendable, Equatable {
    /// A move by this many pixels (dx, dy).
    case move(dx: Double, dy: Double)
    /// Something else (a fade, a resize): progress is how close each frame is to the last.
    case change
  }

  public var kind: Kind
  public var samples: [Sample]
  public var fit: Curve.Fit?
  public var scale: Double

  /// The motion in `store` within `area` between frames `from` and `through`.
  public static func analyze(store: FrameStore, area: Rect, from: Int, through: Int, t0: UInt64, scale: Double = 2)
    -> Motion?
  {
    guard through > from, area.width >= 4, area.height >= 4 else { return nil }
    let times = store.times
    let factor = min(1, 240 / Double(max(area.width, area.height)))
    func gray(_ i: Int) -> Gray { Gray(store.bitmap(i, rect: area).scaled(by: factor)) }
    let start = gray(from)
    let end = gray(through)
    let total = start.distance(to: end)
    guard total > 0 else { return nil }

    // A move: the shift that maps the first frame onto the last, if it explains most of the change.
    var kind = Kind.change
    let dx = Gray.bestShift(start.columns, end.columns)
    let dy = Gray.bestShift(start.rows, end.rows)
    if abs(dx) + abs(dy) >= 2 {
      let residual = start.distance(to: end, shiftedBy: (dx, dy))
      if residual < total * 0.35 { kind = .move(dx: Double(dx) / factor, dy: Double(dy) / factor) }
    }
    let (startColumns, startRows) = (start.columns, start.rows)
    var samples: [Sample] = [Sample(time: Int64(times[from]) - Int64(t0), progress: 0)]
    for i in (from + 1)...through {
      let frame = gray(i)
      let progress: Double
      switch kind {
      case .move(let mx, let my):
        // Where along the move this frame is, searched along the line, overshoot allowed: on the row and column
        // brightness first, then on the pictures near the best step.
        let length = hypot(mx, my) * factor
        let steps = max(Int(length * 1.6), 4)
        func p(_ s: Int) -> Double { -0.3 + 1.6 * Double(s) / Double(steps) }
        func shift(_ s: Int) -> (Int, Int) { (Int((mx * factor * p(s)).rounded()), Int((my * factor * p(s)).rounded())) }
        let (columns, rows) = (frame.columns, frame.rows)
        var coarse = (s: 0, d: Float.infinity)
        for s in 0...steps {
          let (dx, dy) = shift(s)
          let d = Gray.profileDistance(startColumns, columns, dx) + Gray.profileDistance(startRows, rows, dy)
          if d < coarse.d { coarse = (s, d) }
        }
        var best = (s: coarse.s, d: Double.infinity)
        for s in max(coarse.s - 3, 0)...min(coarse.s + 3, steps) {
          let d = start.distance(to: frame, shiftedBy: shift(s))
          if d < best.d { best = (s, d) }
        }
        progress = p(best.s)
      case .change:
        progress = 1 - frame.distance(to: end) / total
      }
      samples.append(Sample(time: Int64(times[i]) - Int64(t0), progress: progress))
    }
    samples[samples.count - 1].progress = kind == .change ? 1 : samples[samples.count - 1].progress
    return Motion(kind: kind, samples: samples, fit: Curve.fit(samples), scale: scale)
  }

  public var line: String {
    var text: String
    switch kind {
    case .move(let dx, let dy):
      let ptX = dx / scale
      let ptY = dy / scale
      var parts: [String] = []
      if abs(ptX) >= 1 { parts.append("\(Int(abs(ptX).rounded())) pt \(ptX > 0 ? "right" : "left")") }
      if abs(ptY) >= 1 { parts.append("\(Int(abs(ptY).rounded())) pt \(ptY > 0 ? "down" : "up")") }
      text = "motion: moved " + parts.joined(separator: " and ")
    case .change:
      text = "motion: changed in place (a fade or resize, not a move)"
    }
    if let fit {
      text += "; closest curve \(fit.curve.description)"
      text += String(format: " (rms error %.0f%%)", fit.error * 100)
      if case .move(let dx, let dy) = kind {
        let over = (samples.map(\.progress).max() ?? 1) - 1
        if over > 0.02 { text += ", overshoots \(Int((over * hypot(dx, dy) / scale).rounded())) pt" }
      }
    }
    return text
  }
}

/// A picture in gray, small, for comparing frames quickly.
struct Gray {
  let width: Int
  let height: Int
  let values: [Float]

  init(_ bitmap: Bitmap) {
    width = bitmap.width
    height = bitmap.height
    var v = [Float](repeating: 0, count: width * height)
    for i in 0..<(width * height) {
      let p = i * 4
      v[i] = 0.114 * Float(bitmap.pixels[p]) + 0.587 * Float(bitmap.pixels[p + 1]) + 0.299 * Float(bitmap.pixels[p + 2])
    }
    values = v
  }

  var columns: [Float] {
    (0..<width).map { x in (0..<height).reduce(Float(0)) { $0 + values[$1 * width + x] } / Float(max(height, 1)) }
  }
  var rows: [Float] {
    (0..<height).map { y in values[(y * width)..<(y * width + width)].reduce(0, +) / Float(max(width, 1)) }
  }

  /// Mean absolute difference.
  func distance(to other: Gray) -> Double { distance(to: other, shiftedBy: (0, 0)) }

  /// Mean absolute difference between this picture moved by `shift` and `other`, over all of `other`: where the
  /// move uncovers the picture, its nearest edge pixel stands in (so moving the content out of view costs it).
  func distance(to other: Gray, shiftedBy shift: (Int, Int)) -> Double {
    let (dx, dy) = shift
    guard width > 0, height > 0, other.width == width, other.height == height else { return .infinity }
    var sum: Double = 0
    for y in 0..<height {
      let sy = min(max(y - dy, 0), height - 1)
      for x in 0..<width {
        let sx = min(max(x - dx, 0), width - 1)
        sum += Double(abs(values[sy * width + sx] - other.values[y * width + x]))
      }
    }
    return sum / Double(width * height)
  }

  /// Mean difference between profile `a` moved by `shift` (its ends extended) and `b`.
  static func profileDistance(_ a: [Float], _ b: [Float], _ shift: Int) -> Float {
    let n = a.count
    guard n > 0, b.count == n else { return .infinity }
    var cost: Float = 0
    for i in 0..<n { cost += abs(a[min(max(i - shift, 0), n - 1)] - b[i]) }
    return cost / Float(n)
  }

  /// The shift of profile `a` that best matches `b`, over all of `b` (`a`'s ends extended).
  static func bestShift(_ a: [Float], _ b: [Float]) -> Int {
    let n = a.count
    guard n > 2, b.count == n else { return 0 }
    var best = (shift: 0, cost: Float.infinity)
    for s in -(n - 1)...(n - 1) {
      var cost: Float = 0
      for i in 0..<n { cost += abs(a[min(max(i - s, 0), n - 1)] - b[i]) }
      let mean = cost / Float(n)
      if mean < best.cost - 1e-4 || (abs(mean - best.cost) < 1e-4 && abs(s) < abs(best.shift)) { best = (s, mean) }
    }
    return best.shift
  }
}

/// The named timing curves apps use, and fitting one to measured progress.
public enum Curve: Sendable, Equatable {
  case bezier(String, Double, Double, Double, Double, duration: Double)
  case spring(response: Double, damping: Double)

  public static let named: [(String, Double, Double, Double, Double)] = [
    ("linear", 0, 0, 1, 1), ("easeIn", 0.42, 0, 1, 1), ("easeOut", 0, 0, 0.58, 1), ("easeInOut", 0.42, 0, 0.58, 1),
  ]

  public var description: String {
    switch self {
    case .bezier(let name, _, _, _, _, let duration): String(format: "%@ %.2f s", name, duration)
    case .spring(let response, let damping): String(format: "spring, response %.2f, damping %.2f", response, damping)
    }
  }

  /// Progress at `t` seconds after the start.
  public func value(at t: Double) -> Double {
    guard t > 0 else { return 0 }
    switch self {
    case .bezier(_, let x1, let y1, let x2, let y2, let duration):
      guard t < duration else { return 1 }
      let x = t / duration
      // Solve bezierX(u) = x by bisection (monotone in u), then take bezierY(u).
      func b(_ u: Double, _ p1: Double, _ p2: Double) -> Double {
        3 * (1 - u) * (1 - u) * u * p1 + 3 * (1 - u) * u * u * p2 + u * u * u
      }
      var lo = 0.0
      var hi = 1.0
      for _ in 0..<30 {
        let mid = (lo + hi) / 2
        if b(mid, x1, x2) < x { lo = mid } else { hi = mid }
      }
      return b((lo + hi) / 2, y1, y2)
    case .spring(let response, let damping):
      let w0 = 2 * Double.pi / response
      if damping < 1 {
        let wd = w0 * sqrt(1 - damping * damping)
        return 1 - exp(-damping * w0 * t) * (cos(wd * t) + damping * w0 / wd * sin(wd * t))
      }
      return 1 - exp(-w0 * t) * (1 + w0 * t)
    }
  }

  public struct Fit: Sendable, Equatable {
    public var curve: Curve
    /// When it started, microseconds from t0.
    public var start: Int64
    /// Root mean square difference in progress (0...1).
    public var error: Double
  }

  /// The curve, start and duration that best explain `samples` (the first is the frame before the motion).
  public static func fit(_ samples: [Motion.Sample]) -> Fit? {
    guard samples.count >= 3 else { return nil }
    let before = samples[0].time
    let first = samples[1].time
    let last = samples.last!.time
    var best: Fit?
    func consider(_ curve: Curve, start: Int64) {
      var sum = 0.0
      for s in samples.dropFirst() {
        let d = s.progress - curve.value(at: Double(s.time - start) / 1_000_000)
        sum += d * d
      }
      let error = sqrt(sum / Double(samples.count - 1))
      if best == nil || error < best!.error - 1e-6 { best = Fit(curve: curve, start: start, error: error) }
    }
    let startSteps = 6
    for k in 0...startSteps {
      let start = before + (first - before) * Int64(k) / Int64(startSteps)
      let span = Double(last - start) / 1_000_000
      guard span > 0 else { continue }
      for (name, x1, y1, x2, y2) in named {
        for d in stride(from: span * 0.6, through: span * 1.5, by: max(span * 0.02, 0.004)) {
          consider(.bezier(name, x1, y1, x2, y2, duration: d), start: start)
        }
      }
      for response in stride(from: 0.1, through: 1.5, by: 0.025) {
        for damping in stride(from: 0.3, through: 1.0, by: 0.05) {
          consider(.spring(response: response, damping: damping), start: start)
        }
      }
    }
    return best
  }
}
