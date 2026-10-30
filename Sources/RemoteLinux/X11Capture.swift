#if os(Linux)
import CRemoteLinux
import Foundation
import RemoteCore

/// A frame in memory: NV12 bytes (luma, then interleaved CbCr), what x264 takes.
public final class NV12Frame: @unchecked Sendable {
  public let data: Data
  public init(data: Data) { self.data = data }
}

/// An X11 window (by id) or the whole screen, captured at the asked frame rate. Frames go out only when the pixels
/// changed, scaled to the asked size and cropped to the viewer's region, as NV12.
public final class X11CaptureSource: CaptureSource, @unchecked Sendable {
  public let window: UInt64?
  public let name: String
  private let queue = DispatchQueue(label: "dev.v57.remote.x11-capture", qos: .userInteractive)
  /// The capture queue's own connection to the X server.
  private var display: OpaquePointer?
  private let lock = NSLock()
  private var timer: DispatchSourceTimer?
  private var settings = CaptureSettings()
  private var latest: VideoFrame?
  private var currentGeometry: CaptureGeometry?
  private var onFrame: (@Sendable (VideoFrame) -> Void)?
  private var lastChecksum: UInt64 = 0
  private var lastSize = (0, 0)

  /// `window` nil captures the whole screen.
  public init(window: UInt64?) {
    self.window = window
    name = window.map { X11Windows.title(of: $0) } ?? "Screen"
  }

  deinit { if let display { rl_display_close(display) } }

  public var lastFrame: VideoFrame? { lock.withLock { latest } }
  public var geometry: CaptureGeometry? { lock.withLock { currentGeometry } }

  public func start(_ settings: CaptureSettings, onFrame: @escaping @Sendable (VideoFrame) -> Void) async throws {
    self.onFrame = onFrame
    await update(settings)
  }

  public func update(_ settings: CaptureSettings) async {
    lock.withLock {
      self.settings = settings
      lastChecksum = 0  // a new region or size sends a frame even if nothing moved
    }
    queue.async { [self] in schedule(fps: settings.fps) }
  }

  public func stop() async {
    queue.sync {
      timer?.cancel()
      timer = nil
    }
  }

  private func schedule(fps: Int) {
    timer?.cancel()
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now(), repeating: 1.0 / Double(max(min(fps, 60), 1)), leeway: .milliseconds(2))
    timer.setEventHandler { [weak self] in self?.capture() }
    self.timer = timer
    timer.resume()
  }

  private func capture() {
    if display == nil { display = rl_display_open(nil) }
    guard let display else { return }
    var x: Int32 = 0
    var y: Int32 = 0
    var width: Int32 = 0
    var height: Int32 = 0
    var stride: Int32 = 0
    guard let pixels = rl_capture(display, window ?? 0, &x, &y, &width, &height, &stride) else { return }
    defer { rl_free(pixels) }
    let settings = lock.withLock { self.settings }
    let region = settings.region.isEmpty ? NormalizedRect.full : settings.region

    // Where on screen this is, for input (X pixels).
    let pid = window.map { X11Windows.processID(of: $0) } ?? 0
    let geometry = CaptureGeometry(
      x: Double(x), y: Double(y), width: Double(width), height: Double(height), displayID: 0,
      processID: window == nil ? nil : pid, windowID: window.map { UInt32(truncatingIfNeeded: $0) })
    lock.withLock { currentGeometry = geometry }

    // The region the viewer shows, scaled to fit the longest side asked for; even sizes for the encoder.
    let cropX = Int(region.x * Double(width))
    let cropY = Int(region.y * Double(height))
    let cropW = max(Int(region.width * Double(width)), 2)
    let cropH = max(Int(region.height * Double(height)), 2)
    let scale = min(1, Double(settings.maxDimension) / Double(max(cropW, cropH)))
    let outW = max(Int(Double(cropW) * scale) & ~1, 16)
    let outH = max(Int(Double(cropH) * scale) & ~1, 16)

    let start = pixels + cropY * Int(stride) + cropX * 4
    let checksum = Self.checksum(start, stride: Int(stride), width: cropW, height: cropH)
    let changed = lock.withLock { () -> Bool in
      defer {
        lastChecksum = checksum
        lastSize = (outW, outH)
      }
      return checksum != lastChecksum || lastSize != (outW, outH)
    }
    guard changed else { return }

    var nv12 = Data(count: outW * outH * 3 / 2)
    nv12.withUnsafeMutableBytes { out in
      rl_bgra_to_nv12(
        start, stride, Int32(cropW), Int32(cropH), out.bindMemory(to: UInt8.self).baseAddress, Int32(outW), Int32(outH))
    }
    let frame = VideoFrame(image: NV12Frame(data: nv12), width: outW, height: outH, time: Clock.now(), region: region)
    lock.withLock { latest = frame }
    onFrame?(frame)
  }

  /// A cheap fingerprint of the pixels (every 7th pixel of every 3rd row), to skip frames where nothing moved.
  private static func checksum(_ start: UnsafeMutablePointer<UInt8>, stride: Int, width: Int, height: Int) -> UInt64 {
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    let words = UnsafeRawPointer(start)
    for y in Swift.stride(from: 0, to: height, by: 3) {
      for x in Swift.stride(from: 0, to: width, by: 7) {
        let value = words.load(fromByteOffset: y * stride + x * 4, as: UInt32.self)
        hash = (hash ^ UInt64(value)) &* 0x100_0000_01b3
      }
    }
    return hash
  }
}

/// The windows a viewer may pick: the window manager's normal client windows that aren't minimized.
public enum X11Windows {
  /// A connection for listing and naming windows from any thread.
  private nonisolated(unsafe) static let display = rl_display_open(nil)
  private static let lock = NSLock()

  public static func list() -> [WindowInfo] {
    lock.withLock {
      guard let display else { return [] }
      var count: Int32 = 0
      guard let ids = rl_windows(display, &count) else { return [] }
      defer { rl_free(ids) }
      // Topmost first, as the other hosts list them.
      return (0..<Int(count)).reversed().compactMap { i -> WindowInfo? in
        let id = ids[i]
        var buffer = [CChar](repeating: 0, count: 512)
        let pid = rl_window_info(display, id, &buffer, buffer.count)
        let title = String(cString: buffer)
        guard !title.isEmpty, pid != getpid() else { return nil }
        var x: Int32 = 0
        var y: Int32 = 0
        var w: Int32 = 0
        var h: Int32 = 0
        guard rl_window_bounds(display, id, &x, &y, &w, &h) != 0, w >= 120, h >= 80 else { return nil }
        return WindowInfo(
          id: UInt32(truncatingIfNeeded: id), app: app(pid: pid), title: title, width: UInt16(clamping: Int(w)),
          height: UInt16(clamping: Int(h)))
      }
    }
  }

  /// X window ids fit in 29 bits, so the 32-bit `WindowInfo.id` is the whole id.
  public static func window(_ id: UInt32) -> UInt64? {
    let id = UInt64(id)
    return lock.withLock {
      guard let display else { return nil }
      var x: Int32 = 0
      var y: Int32 = 0
      var w: Int32 = 0
      var h: Int32 = 0
      return rl_window_bounds(display, id, &x, &y, &w, &h) != 0 ? id : nil
    }
  }

  /// Makes the window's visible part this many pixels; false when the window manager or the app refused.
  public static func resize(_ window: UInt64, width: Int, height: Int) -> Bool {
    lock.withLock {
      guard let display else { return false }
      return rl_window_resize(display, window, Int32(width), Int32(height)) != 0
    }
  }

  public static func title(of window: UInt64) -> String {
    lock.withLock {
      guard let display else { return "" }
      var buffer = [CChar](repeating: 0, count: 512)
      _ = rl_window_info(display, window, &buffer, buffer.count)
      return String(cString: buffer)
    }
  }

  public static func processID(of window: UInt64) -> Int32 {
    lock.withLock {
      guard let display else { return 0 }
      var buffer = [CChar](repeating: 0, count: 8)
      return rl_window_info(display, window, &buffer, buffer.count)
    }
  }

  /// The program's name (/proc/<pid>/comm).
  public static func app(pid: Int32) -> String {
    guard pid > 0, let comm = try? String(contentsOfFile: "/proc/\(pid)/comm", encoding: .utf8) else { return "" }
    return comm.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// The first window whose title or program contains `text` (case-insensitive).
  public static func find(_ text: String) -> UInt64? {
    list().first { $0.title.localizedCaseInsensitiveContains(text) || $0.app.localizedCaseInsensitiveContains(text) }
      .flatMap { window($0.id) }
  }
}
#endif
