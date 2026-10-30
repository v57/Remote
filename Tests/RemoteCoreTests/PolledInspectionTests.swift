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
}
