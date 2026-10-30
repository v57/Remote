import Foundation
import Testing
@testable import RemoteCore

@Suite struct PolledInspectionTests {
  /// A 64×32 picture with rows padded to 300 bytes; `dot` turns one pixel white.
  final class Screen: @unchecked Sendable {
    let lock = NSLock()
    var pixels = [UInt8](repeating: 0, count: 300 * 32)
    func dot(_ x: Int, _ y: Int) { lock.withLock { pixels[y * 300 + x * 4] = 255 } }
  }

  final class Frames: @unchecked Sendable {
    let lock = NSLock()
    var seen: [UInt8] = []
    var count: Int { lock.withLock { seen.count } }
  }

  @Test func handsOnOnlyChangedFrames() async throws {
    let screen = Screen()
    let frames = Frames()
    let inspection = PolledInspection(
      grab: { use in screen.lock.withLock { screen.pixels.withUnsafeBytes { use($0.baseAddress!, 64, 32, 300) } } },
      audio: nil)
    #expect(inspection.audioSource == nil)
    try await inspection.start(
      fps: 100, audio: true,
      onFrame: { frame in
        #expect(frame.width == 64 && frame.height == 32 && frame.bytesPerRow == 300)
        let value = frame.base.load(fromByteOffset: 31 * 300 + 63 * 4, as: UInt8.self)
        frames.lock.withLock { frames.seen.append(value) }
      }, onAudio: { _ in })
    try await Task.sleep(for: .milliseconds(100))
    #expect(frames.count == 1)  // the first frame, then nothing while nothing changes
    screen.dot(63, 31)  // one pixel in the last row's last column
    try await Task.sleep(for: .milliseconds(100))
    await inspection.stop()
    #expect(frames.lock.withLock { frames.seen } == [0, 255])
  }

  @Test func burstsOfSoundLineUp() {
    var clock = AudioClock()
    // Three 10 ms chunks read at once at 1.000 s, then more: back to back from the first.
    let first = clock.stamp(frames: 480, rate: 48_000, now: 1_000_000)
    #expect(first == 990_000)
    #expect(clock.stamp(frames: 480, rate: 48_000, now: 1_000_000) == 1_000_000)
    #expect(clock.stamp(frames: 480, rate: 48_000, now: 1_000_000) == 1_010_000)
    #expect(clock.stamp(frames: 480, rate: 48_000, now: 1_010_000) == 1_020_000)
    #expect(clock.stamp(frames: 480, rate: 48_000, now: 1_040_000) == 1_030_000)
    // After half a second of nothing (a silent loopback), it starts from the arrival again.
    #expect(clock.stamp(frames: 480, rate: 48_000, now: 1_530_000) == 1_520_000)
  }
}

@Suite struct SwiftUIElementsTests {
  @Test func picksTheSharedWindow() {
    let answer = """
      {"windows":[{"title":"Settings","id":7,"width":400,"height":300,"scale":1,"elements":[]},
      {"title":"Gallery","id":42,"width":800,"height":600,"scale":2,"elements":[{"role":"button","label":"Save",\
      "value":"","x":100,"y":40,"width":80,"height":30,"depth":0,"enabled":true}]}]}
      """
    let elements = SwiftUIElements.elements(from: Data(answer.utf8), windowID: 42, title: nil, pixelScale: 2)
    #expect(elements == [UIElement(role: "button", label: "Save", x: 50, y: 20, width: 40, height: 15)])
    #expect(SwiftUIElements.elements(from: Data(answer.utf8), windowID: 9, title: "Settings")?.isEmpty == true)
    #expect(SwiftUIElements.elements(from: Data(answer.utf8), windowID: 9, title: "Other") == nil)
  }
}
