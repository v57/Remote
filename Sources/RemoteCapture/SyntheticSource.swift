#if canImport(CoreVideo)
import CoreGraphics
import CoreVideo
import Foundation
import RemoteCore

/// A moving test pattern: needs no permission, so the whole pipeline can run in tests and in a host started for
/// debugging. The top-left strip encodes the frame number in black and white cells, readable after decoding.
public final class SyntheticSource: CaptureSource, @unchecked Sendable {
  public let name = "Test pattern"
  private let width: Int
  private let height: Int
  private let queue = DispatchQueue(label: "dev.v57.remote.synthetic", qos: .userInteractive)
  private var timer: DispatchSourceTimer?
  private var pool: CVPixelBufferPool?
  private let lock = NSLock()
  private var latest: VideoFrame?
  private var counter: UInt32 = 0
  private var region = NormalizedRect.full
  private var onFrame: (@Sendable (VideoFrame) -> Void)?
  /// Pausing, frame rate and region changes, as the viewer asks.
  public private(set) var updates: [CaptureSettings] = []

  private let noise: Bool

  /// `noise` adds a moving block of random pixels, which no encoder can compress: the stream runs at its bitrate cap,
  /// to load a link like real video does.
  public init(width: Int = 1280, height: Int = 720, noise: Bool = false) {
    self.width = width
    self.height = height
    self.noise = noise
  }

  public var lastFrame: VideoFrame? { lock.withLock { latest } }

  public var geometry: CaptureGeometry? {
    CaptureGeometry(x: 0, y: 0, width: Double(width), height: Double(height), displayID: 0)
  }

  public func start(_ settings: CaptureSettings, onFrame: @escaping @Sendable (VideoFrame) -> Void) async throws {
    let attributes: [String: Any] = [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
      kCVPixelBufferWidthKey as String: width,
      kCVPixelBufferHeightKey as String: height,
      kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
    ]
    CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
    self.onFrame = onFrame
    lock.withLock { region = settings.region.isEmpty ? .full : settings.region }
    schedule(fps: settings.fps)
  }

  public func update(_ settings: CaptureSettings) async {
    lock.withLock {
      updates.append(settings)
      region = settings.region.isEmpty ? .full : settings.region
    }
    queue.async { [self] in schedule(fps: settings.fps) }
  }

  private func schedule(fps: Int) {
    timer?.cancel()
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now(), repeating: 1.0 / Double(max(fps, 1)), leeway: .microseconds(500))
    timer.setEventHandler { [weak self] in
      guard let self, let frame = self.render() else { return }
      self.lock.withLock { self.latest = frame }
      self.onFrame?(frame)
    }
    self.timer = timer
    timer.resume()
  }

  public func stop() async {
    timer?.cancel()
    timer = nil
  }

  /// The frame number drawn into the pattern's top-left strip.
  public static func readFrameNumber(from buffer: CVPixelBuffer) -> UInt32? {
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    let format = CVPixelBufferGetPixelFormatType(buffer)
    let planar = CVPixelBufferIsPlanar(buffer)
    guard let base = planar ? CVPixelBufferGetBaseAddressOfPlane(buffer, 0) : CVPixelBufferGetBaseAddress(buffer)
    else { return nil }
    let stride = planar ? CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) : CVPixelBufferGetBytesPerRow(buffer)
    let bytesPerPixel = format == kCVPixelFormatType_32BGRA ? 4 : 1
    let p = base.assumingMemoryBound(to: UInt8.self)
    var value: UInt32 = 0
    for bit in 0..<32 {
      let x = bit * cell + cell / 2
      let y = cell / 2
      let sample = p[y * stride + x * bytesPerPixel + (bytesPerPixel == 4 ? 1 : 0)]
      if sample > 128 { value |= 1 << UInt32(bit) }
    }
    return value
  }

  static let cell = 16

  private func render() -> VideoFrame? {
    guard let pool else { return nil }
    var buffer: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else { return nil }
    counter &+= 1
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard
      let context = CGContext(
        data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    else { return nil }
    // CoreGraphics draws bottom-up; flip so y grows downward like the screen.
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 1, y: -1)
    let t = Double(counter) / 60
    context.setFillColor(CGColor(red: 0.08, green: 0.09, blue: 0.12, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    // A region draws that part of the pattern over the whole picture; the frame number strip stays put.
    let region = lock.withLock { self.region }
    context.saveGState()
    context.scaleBy(x: 1 / region.width, y: 1 / region.height)
    context.translateBy(x: -region.x * Double(width), y: -region.y * Double(height))
    let bars: [(CGFloat, CGFloat, CGFloat)] = [(0.9, 0.3, 0.3), (0.3, 0.8, 0.4), (0.3, 0.5, 0.95), (0.95, 0.8, 0.3)]
    for (i, c) in bars.enumerated() {
      context.setFillColor(CGColor(red: c.0, green: c.1, blue: c.2, alpha: 1))
      let y = CGFloat(height) * (0.25 + 0.15 * CGFloat(i))
      let x = (CGFloat(width) - 200) * CGFloat(0.5 + 0.5 * sin(t * (1 + Double(i) * 0.3)))
      context.fill(CGRect(x: x, y: y, width: 200, height: 60))
    }
    context.restoreGState()
    // Frame number strip: 32 cells, white = 1.
    let cell = Self.cell
    for bit in 0..<32 {
      let on = counter & (1 << UInt32(bit)) != 0
      context.setFillColor(on ? CGColor(gray: 1, alpha: 1) : CGColor(gray: 0, alpha: 1))
      context.fill(CGRect(x: bit * cell, y: 0, width: cell, height: cell))
    }
    if noise, let base = CVPixelBufferGetBaseAddress(buffer) {
      let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
      let w = min(width / 4, 640)
      let h = min(height / 4, 320)
      let left = Int(Double(width - w) * (0.5 + 0.5 * sin(t * 0.7)))
      let top = Int(Double(height - h) * (0.5 + 0.5 * cos(t * 0.5)))
      for row in top..<top + h { arc4random_buf(base + row * rowBytes + left * 4, w * 4) }
    }
    return VideoFrame(image: buffer, width: width, height: height, time: Clock.now(), region: region)
  }
}
#endif
