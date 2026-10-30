#if os(Linux)
import CRemoteLinux
import Foundation
import RemoteCore

extension X11CaptureSource {
  /// Exact pixels of the same window or screen, grabbed on a connection of their own, and the desktop's sound.
  public func inspection() -> (any InspectionSource)? {
    let display = X11Display()
    let window = self.window ?? 0
    return PolledInspection(
      grab: { use in
        if display.connection == nil { display.connection = rl_display_open(nil) }
        guard let connection = display.connection else { return }
        var x: Int32 = 0
        var y: Int32 = 0
        var width: Int32 = 0
        var height: Int32 = 0
        var stride: Int32 = 0
        guard let pixels = rl_capture(connection, window, &x, &y, &width, &height, &stride) else { return }
        defer { rl_free(pixels) }
        use(UnsafeRawPointer(pixels), Int(width), Int(height), Int(stride))
      },
      audio: LinuxAudio.available ? LinuxAudio.source : nil)
  }
}

extension X11CaptureSource {
  /// The shared window's elements when its app runs on v57's SwiftUI with its element channel on (`launch` turns
  /// it on); nil for other apps and the whole screen: X11 has no accessibility tree to read here.
  public func elements() -> [UIElement]? {
    guard let window else { return nil }
    let pid = X11Windows.processID(of: window)
    guard pid > 0, let data = SwiftUIChannel.ask(pid: pid) else { return nil }
    return SwiftUIElements.elements(from: data, windowID: window, title: X11Windows.title(of: window))
  }

  /// Resizes the shared window (X pixels are points here); the whole screen can't be.
  public func resize(width: Double, height: Double) async -> Bool {
    guard let window else { return false }
    return X11Windows.resize(window, width: Int(width.rounded()), height: Int(height.rounded()))
  }
}

/// A SwiftUI app's element channel: its Unix socket in the user's runtime directory.
enum SwiftUIChannel {
  static func ask(pid: Int32) -> Data? {
    let environment = ProcessInfo.processInfo.environment
    var paths: [String] = []
    if let runtime = environment["XDG_RUNTIME_DIR"], !runtime.isEmpty { paths.append(runtime + "/swiftui-inspect-\(pid)") }
    paths.append("/run/user/\(getuid())/swiftui-inspect-\(pid)")
    paths.append(NSTemporaryDirectory() + "swiftui-inspect-\(getuid())-\(pid)")
    for path in paths where FileManager.default.fileExists(atPath: path) {
      if let data = ask(path: path) { return data }
    }
    return nil
  }

  private static func ask(path: String) -> Data? {
    let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var timeout = timeval(tv_sec: 4, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8CString)
    guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { return nil }
    withUnsafeMutableBytes(of: &address.sun_path) { raw in bytes.withUnsafeBytes { raw.copyMemory(from: $0) } }
    let connected = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard connected == 0 else { return nil }
    let request = Array("elements\n".utf8)
    guard write(fd, request, request.count) == request.count else { return nil }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 65536)
    while true {
      let n = read(fd, &buffer, buffer.count)
      if n <= 0 { break }
      data.append(contentsOf: buffer[0..<n])
    }
    return data.isEmpty ? nil : data
  }
}

/// An X connection for one inspection, closed with it.
final class X11Display: @unchecked Sendable {
  var connection: OpaquePointer?
  deinit { if let connection { rl_display_close(connection) } }
}

/// The desktop's sound from the default output's monitor (PulseAudio or PipeWire), chunks back to back on the clock
/// (`AudioClock`).
enum LinuxAudio {
  /// Whether libpulse-simple can be loaded here.
  static let available = dlopen("libpulse-simple.so.0", RTLD_NOW | RTLD_LOCAL) != nil

  static let source = PolledInspection.Audio(name: "the desktop's sound (the default output)") { onAudio in
    /// Called only from the audio thread, so the clock needs no lock.
    final class Box: @unchecked Sendable {
      let onAudio: @Sendable (AudioChunk) -> Void
      var clock = AudioClock()
      init(_ onAudio: @escaping @Sendable (AudioChunk) -> Void) { self.onAudio = onAudio }
    }
    let box = Unmanaged.passRetained(Box(onAudio))
    guard
      let audio = rl_audio_start(
        { context, samples, frames, channels, rate in
          guard let context, let samples else { return }
          let box = Unmanaged<Box>.fromOpaque(context).takeUnretainedValue()
          let count = Int(frames * channels)
          let time = box.clock.stamp(frames: Int(frames), rate: Double(rate))
          box.onAudio(
            AudioChunk(
              samples: Array(UnsafeBufferPointer(start: samples, count: count)), channels: Int(channels),
              sampleRate: Double(rate), time: time))
        }, box.toOpaque())
    else {
      box.release()
      return nil
    }
    nonisolated(unsafe) let handle = audio
    return {
      rl_audio_stop(handle)
      box.release()
    }
  }
}
#endif
