import CoreVideo
import Foundation
import Testing
@testable import RemoteCapture
@testable import RemoteCodec
@testable import RemoteCore
@testable import RemoteInput
@testable import RemoteKit
@testable import RemoteTransport

/// Collects decoded frame sizes.
final class SizeProbe: @unchecked Sendable {
  private let lock = NSLock()
  private var sizes: [Int] = []
  func add(_ width: Int) { lock.withLock { sizes.append(width) } }
  var widths: [Int] { lock.withLock { sizes } }
}

@Suite(.serialized) struct ResolutionTests {
  /// Feeds `seconds` identical seconds to the ladder, returning the scale after each.
  func run(_ ladder: inout ResolutionLadder, _ seconds: Int, bitrate: Int = 2_000_000, submitted: Int = 60,
    encoded: Int = 60, width: Int = 2560, height: Int = 1600) -> [Double]
  {
    (0..<seconds).map { _ in
      _ = ladder.second(bitrate: bitrate, submitted: submitted, encoded: encoded, width: width, height: height)
      return ladder.scale
    }
  }

  @Test func hungryEncoderStepsDown() {
    var ladder = ResolutionLadder()
    #expect(run(&ladder, 5) == [1, 1, 1, 1, 1], "fed and keeping up")
    #expect(run(&ladder, 6, encoded: 8) == [1, 0.625, 0.625, 0.5, 0.5, 0.5], "two hungry seconds a step, down to 1280")
    var small = ResolutionLadder()
    #expect(run(&small, 6, encoded: 8, width: 1280, height: 720).allSatisfy { $0 == 1 }, "small pictures stay")
    var still = ResolutionLadder()
    #expect(run(&still, 6, submitted: 3, encoded: 1).allSatisfy { $0 == 1 }, "a still window isn't hungry")
    #expect(ResolutionLadder.size(width: 2560, height: 1600, scale: 0.625) == (1600, 1000))
    #expect(ResolutionLadder.size(width: 2560, height: 1792, scale: 0.625) == (1600, 1120))
  }

  @Test func stepsUpWhenTheBitrateGrowsOrTheContentCalms() {
    var ladder = ResolutionLadder()
    _ = run(&ladder, 2, encoded: 8)
    #expect(ladder.scale == 0.625)
    #expect(run(&ladder, 4, bitrate: 2_600_000).last == 1, "30% more bitrate for four seconds")
    _ = run(&ladder, 2, encoded: 8)
    #expect(ladder.scale == 0.625)
    #expect(run(&ladder, 4, submitted: 30, encoded: 30).last == 1, "half the frame rate for four seconds")
  }

  @Test func triesTheLargerStepLessOftenWhileItStaysHungry() {
    var ladder = ResolutionLadder()
    _ = run(&ladder, 2, encoded: 8)
    let waited = run(&ladder, 30)
    #expect(waited.dropLast().allSatisfy { $0 == 0.625 } && waited.last == 1, "tries after 30 s")
    _ = run(&ladder, 2, encoded: 8)
    #expect(ladder.scale == 0.625, "still hungry at full size")
    let longer = run(&ladder, 60)
    #expect(longer.prefix(59).allSatisfy { $0 == 0.625 } && longer.last == 1, "then after 60 s")
  }

  @Test func encoderSwitchesSizeWithAKeyframeTheDecoderFollows() async throws {
    let source = SyntheticSource(width: 2560, height: 1600)
    let captured = FrameList()
    try await source.start(CaptureSettings(fps: 60)) { captured.add($0) }
    #expect(await waitUntil { captured.count >= 20 })
    await source.stop()

    let decoded = SizeProbe()
    let failures = Counter()
    let decoder = VideoToolboxDecoder(onFrame: { decoded.add($0.width) }, onNeedsKeyframe: { failures.increment() })
    let encoded = EncodedList()
    let encoder = try VideoToolboxEncoder(
      settings: EncoderSettings(codec: .hevc, width: 2560, height: 1600, fps: 60, bitrate: 8_000_000)
    ) { frame in
      encoded.add(frame)
      decoder.decode(frame)
    }
    let scaler = FrameScaler()
    let frames = captured.all
    for (i, frame) in frames.prefix(20).enumerated() {
      encoder.encode(i < 10 ? frame : scaler.scale(frame, width: 1280, height: 800), request: .normal)
    }
    #expect(await waitUntil { decoded.widths.count >= 16 })
    let widths = decoded.widths
    #expect(widths.contains(2560))
    #expect(widths.last == 1280)
    #expect(failures.value == 0)
    // One keyframe to start and one for the new size, and no fresh session forced after it.
    #expect(encoded.all.filter(\.isKeyframe).count == 2)
    encoder.invalidate()
    decoder.invalidate()
  }

  @Test func hungryStreamGetsASmallerPicture() async {
    let trust = MemoryTrustStore(["loopback-viewer": "Test iPad"])
    // Noise no encoder can compress, at 2 Mbps: rate control drops most frames at full size.
    let host = RemoteHost(
      configuration: .init(deviceName: "Test Mac", fingerprint: "loopback-host", bitrate: 2_000_000, fps: 60),
      trust: trust, injector: RecordingInjector(),
      makeSource: { SyntheticSource(width: 2560, height: 1600, noise: true) })
    let (hostSide, viewerSide) = LoopbackTransport.pair()
    let viewer = RemoteViewer(deviceName: "Test iPad", connection: viewerSide, trust: MemoryTrustStore())
    let sizes = SizeProbe()
    let infos = InfoList()
    viewer.onFrame = { sizes.add($0.width) }
    viewer.onStateChange = { if case .streaming(let info) = $0 { infos.add(info) } }
    host.accept(hostSide)
    viewer.start()
    #expect(await waitUntil { sizes.widths.contains(2560) })
    #expect(await waitUntil(15) { sizes.widths.suffix(5).count == 5 && sizes.widths.suffix(5).allSatisfy { $0 < 2560 } })
    #expect(infos.all.contains { $0.width < 2560 }, "each size is announced")
    viewer.close()
  }
}

final class FrameList: @unchecked Sendable {
  private let lock = NSLock()
  private var frames: [VideoFrame] = []
  func add(_ f: VideoFrame) { lock.withLock { frames.append(f) } }
  var count: Int { lock.withLock { frames.count } }
  var all: [VideoFrame] { lock.withLock { frames } }
}

final class EncodedList: @unchecked Sendable {
  private let lock = NSLock()
  private var frames: [EncodedFrame] = []
  func add(_ f: EncodedFrame) { lock.withLock { frames.append(f) } }
  var all: [EncodedFrame] { lock.withLock { frames } }
}

final class InfoList: @unchecked Sendable {
  private let lock = NSLock()
  private var infos: [StreamInfo] = []
  func add(_ i: StreamInfo) { lock.withLock { infos.append(i) } }
  var all: [StreamInfo] { lock.withLock { infos } }
}
