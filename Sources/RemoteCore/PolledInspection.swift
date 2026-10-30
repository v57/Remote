import Dispatch
import Foundation

/// An inspection source for hosts whose capture is a plain grab of pixels (X11, GDI): it grabs at the asked frame
/// rate on its own queue and hands on a frame only when a pixel changed (every row compared with the last frame,
/// so a blinking caret counts), stamped with when it was grabbed. Sound comes from `audio`, when the host has it.
public final class PolledInspection: InspectionSource, @unchecked Sendable {
  /// Grabs the content and calls the closure with its pixels (BGRA), or doesn't when there's nothing to grab.
  public typealias Grab = (_ use: (UnsafeRawPointer, _ width: Int, _ height: Int, _ bytesPerRow: Int) -> Void) -> Void

  /// The host's sound: starts delivering chunks and returns what stops it, or nil when there is none.
  public struct Audio: Sendable {
    public var name: String
    public var start: @Sendable (_ onAudio: @escaping @Sendable (AudioChunk) -> Void) -> (@Sendable () -> Void)?
    public init(
      name: String,
      start: @escaping @Sendable (_ onAudio: @escaping @Sendable (AudioChunk) -> Void) -> (@Sendable () -> Void)?
    ) {
      self.name = name
      self.start = start
    }
  }

  private let grab: Grab
  private let audio: Audio?
  private let queue = DispatchQueue(label: "dev.v57.remote.polled-inspection", qos: .userInteractive)
  private var timer: DispatchSourceTimer?
  private var stopAudio: (@Sendable () -> Void)?
  private var last: [UInt8] = []
  private var lastSize = (0, 0)

  public init(grab: @escaping Grab, audio: Audio?) {
    self.grab = grab
    self.audio = audio
  }

  public var audioSource: String? { audio?.name }

  public func start(
    fps: Int, audio wantsAudio: Bool, onFrame: @escaping @Sendable (PixelFrame) -> Void,
    onAudio: @escaping @Sendable (AudioChunk) -> Void
  ) async throws {
    if wantsAudio, let audio { stopAudio = audio.start(onAudio) }
    queue.sync {
      let timer = DispatchSource.makeTimerSource(queue: queue)
      timer.schedule(deadline: .now(), repeating: 1.0 / Double(max(min(fps, 120), 1)), leeway: .milliseconds(1))
      timer.setEventHandler { [weak self] in self?.poll(onFrame) }
      self.timer = timer
      timer.resume()
    }
  }

  public func stop() async {
    queue.sync {
      timer?.cancel()
      timer = nil
      last = []
    }
    stopAudio?()
    stopAudio = nil
  }

  private func poll(_ onFrame: (PixelFrame) -> Void) {
    let time = Clock.now()
    grab { base, width, height, bytesPerRow in
      let row = width * 4
      if (width, height) != lastSize || last.count != row * height {
        last = [UInt8](repeating: 0, count: row * height)
        lastSize = (width, height)
      } else {
        var same = true
        last.withUnsafeBytes { previous in
          for y in 0..<height where memcmp(base + y * bytesPerRow, previous.baseAddress! + y * row, row) != 0 {
            same = false
            break
          }
        }
        if same { return }
      }
      last.withUnsafeMutableBytes { copy in
        for y in 0..<height { memcpy(copy.baseAddress! + y * row, base + y * bytesPerRow, row) }
      }
      onFrame(PixelFrame(base: base, width: width, height: height, bytesPerRow: bytesPerRow, time: time))
    }
  }
}

/// Times for sound that arrives in bursts (several chunks read at once, nothing at all while a loopback is silent):
/// each chunk follows the last one sample for sample, and the stream starts over from the time of arrival only after
/// a pause, so overlapping arrival stamps never put two chunks on the same moment.
public struct AudioClock: Sendable {
  private var next: UInt64?
  public init() {}

  /// When a chunk of `frames` that arrived at `now` started.
  public mutating func stamp(frames: Int, rate: Double, now: UInt64 = Clock.now()) -> UInt64 {
    let length = UInt64(Double(frames) / rate * 1_000_000)
    let arrived = now - min(length, now)
    var start = next ?? arrived
    // Arrived well after where the stream was (a pause), or the stream ran far ahead of arrivals: start over. Within
    // a burst the stamps run ahead of the arrival by up to the burst's length, which keeps them in order.
    if arrived > start + 40_000 || start + length > now + 50_000 { start = arrived }
    next = start + length
    return start
  }
}
