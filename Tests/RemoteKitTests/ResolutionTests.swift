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
  @Test func stepsFollowTheBitrate() {
    #expect(RemoteHost.step(for: 20_000_000, width: 2560, height: 1600, fps: 60) == 1)
    #expect(RemoteHost.step(for: 5_000_000, width: 2560, height: 1600, fps: 60) == 0.625)
    #expect(RemoteHost.step(for: 2_000_000, width: 2560, height: 1600, fps: 60) == 0.5)
    // A still window sends few frames, each with room for full size.
    #expect(RemoteHost.step(for: 3_000_000, width: 2560, height: 1600, fps: 15) == 1)
    // Small pictures stay as they are.
    #expect(RemoteHost.step(for: 2_000_000, width: 1280, height: 720, fps: 60) == 1)
    #expect(RemoteHost.size(width: 2560, height: 1600, scale: 0.625) == (1600, 1000))
    #expect(RemoteHost.size(width: 2560, height: 1792, scale: 0.625) == (1600, 1120))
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

  @Test func lowBitrateStreamsASmallerPicture() async {
    let trust = MemoryTrustStore(["loopback-viewer": "Test iPad"])
    let host = RemoteHost(
      configuration: .init(deviceName: "Test Mac", fingerprint: "loopback-host", bitrate: 2_000_000, fps: 60),
      trust: trust, injector: RecordingInjector(), makeSource: { SyntheticSource(width: 2560, height: 1600) })
    let (hostSide, viewerSide) = LoopbackTransport.pair()
    let viewer = RemoteViewer(deviceName: "Test iPad", connection: viewerSide, trust: MemoryTrustStore())
    let sizes = SizeProbe()
    let infos = InfoList()
    viewer.onFrame = { sizes.add($0.width) }
    viewer.onStateChange = { if case .streaming(let info) = $0 { infos.add(info) } }
    host.accept(hostSide)
    viewer.start()
    #expect(await waitUntil { sizes.widths.count >= 10 })
    #expect(sizes.widths.allSatisfy { $0 == 1280 })
    #expect(infos.all.first?.width == 1280)
    #expect(infos.all.first?.height == 800)
    viewer.close()
  }

  @Test func lossStepsTheResolutionDownMidStream() async {
    let trust = MemoryTrustStore(["loopback-viewer": "Test iPad"])
    let host = RemoteHost(
      configuration: .init(deviceName: "Test Mac", fingerprint: "loopback-host", fps: 60),
      trust: trust, injector: RecordingInjector(), makeSource: { SyntheticSource(width: 2560, height: 1600) })
    // Loss beyond what parity covers cuts the bitrate a fifth each second, from 8 Mbps (1600×1000) to under what
    // 1600×1000 needs.
    let (hostSide, viewerSide) = LoopbackTransport.pair(datagramLoss: 0.15)
    let viewer = RemoteViewer(deviceName: "Test iPad", connection: viewerSide, trust: MemoryTrustStore())
    let sizes = SizeProbe()
    viewer.onFrame = { sizes.add($0.width) }
    host.accept(hostSide)
    viewer.start()
    #expect(await waitUntil { sizes.widths.contains(1600) })
    #expect(await waitUntil(15) { sizes.widths.suffix(5).count == 5 && sizes.widths.suffix(5).allSatisfy { $0 == 1280 } })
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
