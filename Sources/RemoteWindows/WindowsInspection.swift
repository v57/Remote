#if os(Windows)
import CRemoteWindows
import Foundation
import RemoteCore
import WinSDK

extension GDICaptureSource {
  /// Exact pixels of the same window or screen through GDI, and the default output's sound (WASAPI loopback).
  public func inspection() -> (any InspectionSource)? {
    nonisolated(unsafe) let window = self.window
    return PolledInspection(
      grab: { use in
        var width: Int32 = 0
        var height: Int32 = 0
        var stride: Int32 = 0
        guard let pixels = rw_capture(window.map { UnsafeMutableRawPointer($0) }, &width, &height, &stride) else {
          return
        }
        defer { rw_free(pixels) }
        use(UnsafeRawPointer(pixels), Int(width), Int(height), Int(stride))
      },
      audio: WindowsAudio.source)
  }
}

extension GDICaptureSource {
  /// Resizes the shared window (the host is DPI aware, so pixels are its points); the whole screen can't be.
  public func resize(width: Double, height: Double) async -> Bool {
    guard let window else { return false }
    return rw_window_resize(UnsafeMutableRawPointer(window), Int32(width.rounded()), Int32(height.rounded())) != 0
  }
}

/// The default output's sound through WASAPI loopback, chunks back to back on the clock (`AudioClock`).
enum WindowsAudio {
  static let source = PolledInspection.Audio(name: "the PC's sound (the default output)") { onAudio in
    /// Called only from the audio thread, so the clock needs no lock.
    final class Box: @unchecked Sendable {
      let onAudio: @Sendable (AudioChunk) -> Void
      var clock = AudioClock()
      init(_ onAudio: @escaping @Sendable (AudioChunk) -> Void) { self.onAudio = onAudio }
    }
    let box = Unmanaged.passRetained(Box(onAudio))
    guard
      let audio = rw_audio_start(
        { context, samples, frames, channels, rate in
          guard let context, let samples else { return }
          let box = Unmanaged<Box>.fromOpaque(context).takeUnretainedValue()
          let time = box.clock.stamp(frames: Int(frames), rate: Double(rate))
          box.onAudio(
            AudioChunk(
              samples: Array(UnsafeBufferPointer(start: samples, count: Int(frames * channels))),
              channels: Int(channels), sampleRate: Double(rate), time: time))
        }, box.toOpaque())
    else {
      box.release()
      return nil
    }
    nonisolated(unsafe) let handle = audio
    return {
      rw_audio_stop(handle)
      box.release()
    }
  }
}
#endif
