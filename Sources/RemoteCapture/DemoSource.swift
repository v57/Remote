#if canImport(CoreVideo)
import CoreVideo
import Foundation
import RemoteCore
import RemoteInspect

/// A small app made of pixels, for checking the agent tools without permissions or anyone's real apps: an
/// Animate button pinned to the bottom-right corner that slides a card across with an ease-in-out curve over
/// 400 ms and plays a 1 kHz beep 20 ms after the click and a 440 Hz thud when the card lands, a Reset button, a
/// click counter and a name field that takes typing. It draws only when something changes, lists its elements, and
/// resizes on request, at 2 pixels per point like a Retina window.
public final class DemoSource: CaptureSource, InteractiveSource, @unchecked Sendable {
  public let name = "Demo app"
  public static let animation: UInt64 = 400_000
  public static let beepDelay: UInt64 = 20_000
  let scale = 2.0
  private let lock = NSLock()
  private var width: Double
  private var height: Double
  private var clicks = 0
  private var typed = ""
  private var cardAtRight = false
  /// The card's move: start time and direction.
  private var move: (start: UInt64, toRight: Bool)?
  /// Tones: start (on `Clock`), frequency, length (µs).
  private var tones: [(start: UInt64, hz: Double, length: UInt64)] = []
  private var latest: VideoFrame?
  private var onFrame: (@Sendable (VideoFrame) -> Void)?
  private var listeners: [UInt64: @Sendable (PixelFrame) -> Void] = [:]
  private var audioListeners: [UInt64: @Sendable (AudioChunk) -> Void] = [:]
  private var nextListener: UInt64 = 0
  private var timer: DispatchSourceTimer?
  private var audioTimer: DispatchSourceTimer?
  private var audioEnd: UInt64 = 0
  private let queue = DispatchQueue(label: "dev.v57.remote.demo", qos: .userInteractive)
  private var pool: CVPixelBufferPool?
  private var poolSize: (Int, Int) = (0, 0)

  public init(width: Double = 960, height: Double = 600) {
    self.width = width
    self.height = height
  }

  public var lastFrame: VideoFrame? { lock.withLock { latest } }
  public var geometry: CaptureGeometry? {
    lock.withLock { CaptureGeometry(x: 0, y: 0, width: width, height: height, displayID: 0, pixelScale: scale) }
  }

  public func start(_ settings: CaptureSettings, onFrame: @escaping @Sendable (VideoFrame) -> Void) async throws {
    lock.withLock { self.onFrame = onFrame }
    queue.async { self.draw() }
  }

  public func update(_ settings: CaptureSettings) async {
    queue.async { self.draw() }
  }

  public func stop() async {
    lock.withLock { onFrame = nil }
  }

  public func resize(width: Double, height: Double) async -> Bool {
    lock.withLock {
      self.width = max(320, width)
      self.height = max(240, height)
    }
    queue.async { self.draw() }
    return true
  }

  // MARK: Layout (points)

  struct Layout {
    var animate: PointRect
    var reset: PointRect
    var card: PointRect
    var field: PointRect
    var title: PointRect
    var counter: PointRect
  }

  private func layout(at now: UInt64) -> Layout {
    let animate = PointRect(x: width - 24 - 140, y: height - 24 - 44, width: 140, height: 44)
    let reset = PointRect(x: animate.x - 12 - 110, y: animate.y, width: 110, height: 44)
    let left = 40.0
    let right = width - 40 - 200
    var progress = cardAtRight ? 1.0 : 0.0
    if let move {
      let t = Double(now > move.start ? now - move.start : 0) / Double(Self.animation)
      let eased = Curve.bezier("easeInOut", 0.42, 0, 0.58, 1, duration: 1).value(at: min(t, 1))
      progress = move.toRight ? eased : 1 - eased
    }
    let card = PointRect(x: left + (right - left) * progress, y: 200, width: 200, height: 120)
    return Layout(
      animate: animate, reset: reset, card: card, field: PointRect(x: 24, y: 120, width: 320, height: 40),
      title: PointRect(x: 24, y: 24, width: 300, height: 28), counter: PointRect(x: 24, y: 70, width: 300, height: 20))
  }

  public func elements() -> [UIElement]? {
    lock.withLock {
      let l = layout(at: Clock.now())
      func e(_ role: String, _ label: String, _ r: PointRect, value: String = "") -> UIElement {
        UIElement(role: role, label: label, value: value, x: r.x, y: r.y, width: r.width, height: r.height)
      }
      return [
        e("text", "Remote demo", l.title), e("text", "Clicks: \(clicks)", l.counter),
        e("textfield", "Name", l.field, value: typed), e("group", "Card", l.card), e("button", "Reset", l.reset),
        e("button", "Animate", l.animate),
      ]
    }
  }

  // MARK: Input

  public func receive(_ event: InputEvent) {
    let now = Clock.now()
    lock.lock()
    let l = layout(at: now)
    var changed = false
    switch event {
    case .pointerButton(.left, false, let x, let y, _):
      let p = (Double(x) * width, Double(y) * height)
      func hit(_ r: PointRect) -> Bool { p.0 >= r.x && p.0 < r.x + r.width && p.1 >= r.y && p.1 < r.y + r.height }
      if hit(l.animate) {
        clicks += 1
        startMove(at: now)
        changed = true
      } else if hit(l.reset) {
        clicks += 1
        move = nil
        cardAtRight = false
        changed = true
      }
    case .text(let text):
      typed += text
      changed = true
    case .key(0x2A, true, _):
      if !typed.isEmpty { typed.removeLast() }
      changed = true
    case .key(0x28, true, _):
      startMove(at: now)
      changed = true
    default:
      break
    }
    lock.unlock()
    if changed { queue.async { self.draw() } }
  }

  /// Under the lock.
  private func startMove(at now: UInt64) {
    let toRight = move.map { !$0.toRight } ?? !cardAtRight
    move = (now, toRight)
    tones.append((now + Self.beepDelay, 1000, 60_000))
    tones.append((now + Self.animation, 440, 120_000))
    queue.async { self.runAnimation() }
  }

  private func runAnimation() {
    guard timer == nil else { return }
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now(), repeating: 1.0 / 60, leeway: .microseconds(500))
    timer.setEventHandler { [weak self] in
      guard let self else { return }
      let done = self.lock.withLock { () -> Bool in
        guard let move = self.move else { return true }
        if Clock.now() >= move.start + Self.animation {
          self.cardAtRight = move.toRight
          self.move = nil
          return true
        }
        return false
      }
      self.draw()
      if done {
        self.timer?.cancel()
        self.timer = nil
      }
    }
    self.timer = timer
    timer.resume()
  }

  // MARK: Drawing

  private func render(at now: UInt64) -> Bitmap {
    lock.lock()
    let l = layout(at: now)
    let (w, h, clicks, typed) = (width, height, clicks, typed)
    lock.unlock()
    let s = scale
    var b = Bitmap(width: Int(w * s), height: Int(h * s), fill: Color(hex: 0xF2F2F7))
    func px(_ r: PointRect) -> Rect { r.pixels(scale: s) }
    b.text("Remote demo", at: Int(l.title.x * s), Int(l.title.y * s), Color(hex: 0x1C1C1E), scale: 4)
    b.text("Clicks: \(clicks)", at: Int(l.counter.x * s), Int(l.counter.y * s), Color(hex: 0x3A3A3C), scale: 3)
    b.fill(px(l.field), .white)
    b.stroke(px(l.field), Color(hex: 0xC7C7CC), thickness: 2)
    b.text(typed.isEmpty ? "Name" : typed, at: Int((l.field.x + 10) * s), Int((l.field.y + 12) * s), typed.isEmpty ? Color(hex: 0xAEAEB2) : Color(hex: 0x1C1C1E), scale: 3)
    b.fill(px(l.card), Color(hex: 0xFF375F))
    b.text("Card", at: Int((l.card.x + 16) * s), Int((l.card.y + 16) * s), .white, scale: 4)
    b.fill(px(l.reset), Color(hex: 0xD1D1D6))
    b.text("Reset", at: Int((l.reset.x + 25) * s), Int((l.reset.y + 15) * s), Color(hex: 0x1C1C1E), scale: 3)
    b.fill(px(l.animate), Color(hex: 0x0A84FF))
    b.text("Animate", at: Int((l.animate.x + 22) * s), Int((l.animate.y + 15) * s), .white, scale: 3)
    return b
  }

  /// Renders the current state and hands it to the stream and every inspection.
  private func draw() {
    let now = Clock.now()
    let bitmap = render(at: now)
    bitmap.pixels.withUnsafeBytes { raw in
      let frame = PixelFrame(
        base: raw.baseAddress!, width: bitmap.width, height: bitmap.height, bytesPerRow: bitmap.width * 4, time: now)
      for listener in lock.withLock({ Array(listeners.values) }) { listener(frame) }
    }
    guard let buffer = pixelBuffer(bitmap) else { return }
    let video = VideoFrame(image: buffer, width: bitmap.width, height: bitmap.height, time: now)
    let onFrame = lock.withLock { () -> (@Sendable (VideoFrame) -> Void)? in
      latest = video
      return self.onFrame
    }
    onFrame?(video)
  }

  private func pixelBuffer(_ bitmap: Bitmap) -> CVPixelBuffer? {
    if poolSize != (bitmap.width, bitmap.height) {
      let attributes: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: bitmap.width, kCVPixelBufferHeightKey as String: bitmap.height,
        kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
      ]
      pool = nil
      CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
      poolSize = (bitmap.width, bitmap.height)
    }
    guard let pool else { return nil }
    var buffer: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else { return nil }
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
    guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
    bitmap.pixels.withUnsafeBytes { src in
      for row in 0..<bitmap.height {
        (base + row * rowBytes).copyMemory(from: src.baseAddress! + row * bitmap.width * 4, byteCount: bitmap.width * 4)
      }
    }
    return buffer
  }

  // MARK: Inspection

  public func inspection() -> (any InspectionSource)? { DemoInspection(demo: self) }

  func addListener(_ frame: @escaping @Sendable (PixelFrame) -> Void, audio: (@Sendable (AudioChunk) -> Void)?) -> UInt64 {
    let id = lock.withLock { () -> UInt64 in
      nextListener += 1
      listeners[nextListener] = frame
      if let audio { audioListeners[nextListener] = audio }
      return nextListener
    }
    if audio != nil { queue.async { self.startAudio() } }
    queue.async { self.draw() }
    return id
  }

  func removeListener(_ id: UInt64) {
    lock.withLock {
      listeners[id] = nil
      audioListeners[id] = nil
    }
  }

  /// Sound in 10 ms chunks while anyone listens: the tones, silence between them.
  private func startAudio() {
    guard audioTimer == nil else { return }
    audioEnd = Clock.now()
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now(), repeating: 0.01, leeway: .microseconds(500))
    timer.setEventHandler { [weak self] in self?.produceAudio() }
    audioTimer = timer
    timer.resume()
  }

  private func produceAudio() {
    let rate = 48_000.0
    let now = Clock.now()
    let (listeners, tones) = lock.withLock { (Array(audioListeners.values), self.tones) }
    if listeners.isEmpty {
      audioTimer?.cancel()
      audioTimer = nil
      return
    }
    let frames = Int(Double(now - audioEnd) / 1_000_000 * rate)
    guard frames > 0 else { return }
    var samples = [Float](repeating: 0, count: frames * 2)
    for i in 0..<frames {
      let t = audioEnd + UInt64(Double(i) / rate * 1_000_000)
      var v = 0.0
      for tone in tones where t >= tone.start && t < tone.start + tone.length {
        let local = Double(t - tone.start) / 1_000_000
        let envelope = min(1, local / 0.003, Double(tone.start + tone.length - t) / 1_000_000 / 0.01)
        v += 0.5 * envelope * sin(2 * .pi * tone.hz * local)
      }
      samples[i * 2] = Float(v)
      samples[i * 2 + 1] = Float(v)
    }
    let chunk = AudioChunk(samples: samples, channels: 2, sampleRate: rate, time: audioEnd)
    audioEnd += UInt64(Double(frames) / rate * 1_000_000)
    for listener in listeners { listener(chunk) }
  }
}

final class DemoInspection: InspectionSource, @unchecked Sendable {
  weak var demo: DemoSource?
  private var id: UInt64?

  init(demo: DemoSource) { self.demo = demo }

  var audioSource: String? { "the demo app" }

  func start(
    fps: Int, audio: Bool, onFrame: @escaping @Sendable (PixelFrame) -> Void,
    onAudio: @escaping @Sendable (AudioChunk) -> Void
  ) async throws {
    id = demo?.addListener(onFrame, audio: audio ? onAudio : nil)
  }

  func stop() async {
    if let id { demo?.removeListener(id) }
    id = nil
  }
}
#endif
