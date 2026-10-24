#if os(Windows)
import CRemoteWindows
import Foundation
import RemoteCore
import WinSDK

/// A frame in memory: NV12 bytes (luma, then interleaved CbCr), what the Windows encoder takes.
public final class NV12Frame: @unchecked Sendable {
  public let data: Data
  public init(data: Data) { self.data = data }
}

/// A window (by handle) or the whole virtual screen, captured through GDI at the asked frame rate. Frames go out
/// only when the pixels changed, scaled to the asked size and cropped to the viewer's region, as NV12.
public final class GDICaptureSource: CaptureSource, @unchecked Sendable {
  public let window: HWND?
  public let name: String
  private let queue = DispatchQueue(label: "dev.v57.remote.gdi-capture", qos: .userInteractive)
  private let lock = NSLock()
  private var timer: DispatchSourceTimer?
  private var settings = CaptureSettings()
  private var latest: VideoFrame?
  private var currentGeometry: CaptureGeometry?
  private var onFrame: (@Sendable (VideoFrame) -> Void)?
  private var lastChecksum: UInt64 = 0
  private var lastSize = (0, 0)

  /// `window` nil captures the whole virtual screen.
  public init(window: HWND?) {
    self.window = window
    name = window.map { WindowsWindows.title(of: $0) } ?? "Screen"
  }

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
    var width: Int32 = 0
    var height: Int32 = 0
    var stride: Int32 = 0
    guard let pixels = rw_capture(window.map { UnsafeMutableRawPointer($0) }, &width, &height, &stride) else { return }
    defer { rw_free(pixels) }
    let settings = lock.withLock { self.settings }
    let region = settings.region.isEmpty ? NormalizedRect.full : settings.region

    // Where on screen this is, for input (pixels: the host is DPI aware).
    var origin = (x: 0, y: 0)
    if let window {
      var x: Int32 = 0
      var y: Int32 = 0
      var w: Int32 = 0
      var h: Int32 = 0
      rw_window_bounds(UnsafeMutableRawPointer(window), &x, &y, &w, &h)
      origin = (Int(x), Int(y))
    } else {
      origin = (Int(GetSystemMetrics(SM_XVIRTUALSCREEN)), Int(GetSystemMetrics(SM_YVIRTUALSCREEN)))
    }
    var pid: DWORD = 0
    if let window { GetWindowThreadProcessId(window, &pid) }
    let geometry = CaptureGeometry(
      x: Double(origin.x), y: Double(origin.y), width: Double(width), height: Double(height), displayID: 0,
      processID: window == nil ? nil : Int32(pid), windowID: window.map { UInt32(UInt(bitPattern: $0)) })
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
      rw_bgra_to_nv12(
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

/// The top-level windows a viewer may pick.
public enum WindowsWindows {
  public static func list() -> [WindowInfo] {
    final class Box { var windows: [HWND] = [] }
    let box = Box()
    let context = Unmanaged.passUnretained(box).toOpaque()
    EnumWindows({ hwnd, parameter in
      guard let hwnd else { return true }
      let box = Unmanaged<Box>.fromOpaque(UnsafeRawPointer(bitPattern: UInt(parameter))!).takeUnretainedValue()
      box.windows.append(hwnd)
      return true
    }, LPARAM(Int(bitPattern: context)))
    return box.windows.compactMap { hwnd in
      // Not the host's own console.
      guard IsWindowVisible(hwnd), GetWindow(hwnd, UINT(GW_OWNER)) == nil, hwnd != GetConsoleWindow() else { return nil }
      let style = GetWindowLongW(hwnd, GWL_EXSTYLE)
      if style & Int32(WS_EX_TOOLWINDOW) != 0 { return nil }
      var cloaked: DWORD = 0
      DwmGetWindowAttribute(hwnd, DWORD(DWMWA_CLOAKED.rawValue), &cloaked, DWORD(MemoryLayout<DWORD>.size))
      if cloaked != 0 { return nil }
      let title = title(of: hwnd)
      guard !title.isEmpty else { return nil }
      var x: Int32 = 0
      var y: Int32 = 0
      var w: Int32 = 0
      var h: Int32 = 0
      rw_window_bounds(UnsafeMutableRawPointer(hwnd), &x, &y, &w, &h)
      let width = Int(w)
      let height = Int(h)
      guard width >= 120, height >= 80 else { return nil }
      return WindowInfo(
        id: UInt32(UInt(bitPattern: hwnd)), app: app(of: hwnd), title: title, width: UInt16(clamping: width),
        height: UInt16(clamping: height))
    }
  }

  public static func window(_ id: UInt32) -> HWND? {
    guard let hwnd = HWND(bitPattern: UInt(id)), IsWindow(hwnd) else { return nil }
    return hwnd
  }

  public static func title(of hwnd: HWND) -> String {
    var buffer = [WCHAR](repeating: 0, count: 512)
    let length = GetWindowTextW(hwnd, &buffer, Int32(buffer.count))
    return String(decoding: buffer.prefix(Int(length)), as: UTF16.self)
  }

  /// The program's file name without ".exe".
  public static func app(of hwnd: HWND) -> String {
    var pid: DWORD = 0
    GetWindowThreadProcessId(hwnd, &pid)
    guard let process = OpenProcess(DWORD(PROCESS_QUERY_LIMITED_INFORMATION), false, pid) else { return "" }
    defer { CloseHandle(process) }
    var buffer = [WCHAR](repeating: 0, count: 1024)
    var size = DWORD(buffer.count)
    guard QueryFullProcessImageNameW(process, 0, &buffer, &size) else { return "" }
    let path = String(decoding: buffer.prefix(Int(size)), as: UTF16.self)
    let file = path.split(separator: "\\").last.map(String.init) ?? path
    return file.hasSuffix(".exe") ? String(file.dropLast(4)) : file
  }

  /// The first visible window whose title contains `text` (case-insensitive).
  public static func find(_ text: String) -> HWND? {
    list().first { $0.title.localizedCaseInsensitiveContains(text) || $0.app.localizedCaseInsensitiveContains(text) }
      .flatMap { window($0.id) }
  }
}
#endif
