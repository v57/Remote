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
  /// Resizes the shared window (X pixels are points here); the whole screen can't be.
  public func resize(width: Double, height: Double) async -> Bool {
    guard let window else { return false }
    return X11Windows.resize(window, width: Int(width.rounded()), height: Int(height.rounded()))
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
