import Foundation
import Testing
@testable import RemoteCore

@Suite struct WireTests {
  @Test func controlMessagesRoundTrip() throws {
    let messages: [ControlMessage] = [
      .hello(Hello(role: .viewer, deviceName: "iPad Pro", codecs: [.hevc, .h264], maxDimension: 2732, maxFPS: 120)),
      .pairing(.pending(code: "042917")),
      .pairing(.approved),
      .pairing(.denied),
      .streamStarted(StreamInfo(codec: .hevc, width: 2560, height: 1600, fps: 60, bitrate: 20_000_000)),
      .requestKeyframe,
      .input(.pointerMove(x: 0.25, y: 0.75)),
      .input(.pointerButton(.right, down: true, x: 0.5, y: 0.5, clicks: 2)),
      .input(.scroll(dx: -3.5, dy: 12, continuous: true)),
      .input(.key(usage: 0x04, down: true, modifiers: [.command, .shift])),
      .input(.text("héllo 🌍")),
      .ping(123_456_789),
      .pong(987_654_321),
      .bye(reason: ""),
      .bye(reason: "Busy with another viewer."),
    ]
    for m in messages {
      #expect(try ControlMessage(decoding: m.encoded()) == m)
    }
  }

  @Test func truncatedMessageThrows() {
    let data = ControlMessage.streamStarted(StreamInfo(codec: .hevc, width: 1, height: 1, fps: 1, bitrate: 1)).encoded()
    #expect(throws: WireError.truncated) { try ControlMessage(decoding: data.dropLast()) }
  }

  @Test func keyTablesAreConsistent() {
    #expect(KeyCodes.macVirtualKeyByUsage[0x04] == 0x00)  // a
    #expect(KeyCodes.usageByMacVirtualKey[0x24] == 0x28)  // return
    for (key, usage) in KeyCodes.usageByMacVirtualKey {
      #expect(KeyCodes.macVirtualKeyByUsage[usage] == key)
    }
  }
}

@Suite struct FrameAssemblerTests {
  func frame(_ index: UInt32, key: Bool, size: Int) -> EncodedFrame {
    EncodedFrame(
      index: index, time: UInt64(index) * 16_000, codec: .hevc, isKeyframe: key,
      parameterSets: key ? [Data([1, 2, 3]), Data([4, 5])] : [],
      data: Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(index)) }))
  }

  final class Sink: @unchecked Sendable {
    var frames: [EncodedFrame] = []
    var losses = 0
  }

  func assembler() -> (FrameAssembler, Sink) {
    let a = FrameAssembler()
    let sink = Sink()
    a.onFrame = { sink.frames.append($0) }
    a.onLoss = { sink.losses += 1 }
    return (a, sink)
  }

  @Test func reassemblesInAnyOrder() {
    let (a, sink) = assembler()
    let f = frame(0, key: true, size: 5000)
    let packets = MediaPacket.packetize(f, maxDatagramSize: 1200)
    #expect(packets.count == 5)
    #expect(packets.allSatisfy { $0.count <= 1200 })
    for p in packets.reversed() { a.receive(p, now: 0) }
    #expect(sink.frames == [f])
  }

  @Test func waitsForKeyframeFirst() {
    let (a, sink) = assembler()
    for p in MediaPacket.packetize(frame(5, key: false, size: 100), maxDatagramSize: 1200) { a.receive(p, now: 0) }
    #expect(sink.frames.isEmpty)
    let key = frame(6, key: true, size: 100)
    for p in MediaPacket.packetize(key, maxDatagramSize: 1200) { a.receive(p, now: 0) }
    #expect(sink.frames == [key])
  }

  @Test func lossDropsUntilNextKeyframe() {
    let (a, sink) = assembler()
    let f0 = frame(0, key: true, size: 3000)
    for p in MediaPacket.packetize(f0, maxDatagramSize: 1200) { a.receive(p, now: 0) }
    // Frame 1 loses its middle fragment.
    var f1 = MediaPacket.packetize(frame(1, key: false, size: 3000), maxDatagramSize: 1200)
    f1.remove(at: 1)
    for p in f1 { a.receive(p, now: 1) }
    for p in MediaPacket.packetize(frame(2, key: false, size: 3000), maxDatagramSize: 1200) { a.receive(p, now: 2) }
    // Frame 3 arriving gives up on frame 1; frames 2 and 3 can't be decoded without it.
    for p in MediaPacket.packetize(frame(3, key: false, size: 3000), maxDatagramSize: 1200) { a.receive(p, now: 3) }
    // One frame lost; every frame that completes while waiting repeats the keyframe request.
    #expect(a.lostFrames == 1)
    #expect(sink.losses >= 1)
    #expect(sink.frames.map(\.index) == [0])
    let f4 = frame(4, key: true, size: 3000)
    for p in MediaPacket.packetize(f4, maxDatagramSize: 1200) { a.receive(p, now: 4) }
    #expect(sink.frames.map(\.index) == [0, 4])
  }

  @Test func timeoutCountsAsLoss() {
    let (a, sink) = assembler()
    for p in MediaPacket.packetize(frame(0, key: true, size: 100), maxDatagramSize: 1200) { a.receive(p, now: 0) }
    var f1 = MediaPacket.packetize(frame(1, key: false, size: 3000), maxDatagramSize: 1200)
    f1.removeLast()
    for p in f1 { a.receive(p, now: 10) }
    for p in MediaPacket.packetize(frame(2, key: false, size: 100), maxDatagramSize: 1200) { a.receive(p, now: 200_000) }
    #expect(sink.losses == 1)
  }

  @Test func ignoresDuplicates() {
    let (a, sink) = assembler()
    let packets = MediaPacket.packetize(frame(0, key: true, size: 2000), maxDatagramSize: 1200)
    for p in packets + packets { a.receive(p, now: 0) }
    #expect(sink.frames.count == 1)
  }
}
