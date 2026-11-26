import Foundation
import Testing
@testable import RemoteCore

@Suite struct WireTests {
  @Test func controlMessagesRoundTrip() throws {
    let messages: [ControlMessage] = [
      .hello(
        Hello(
          role: .viewer, deviceName: "iPad Pro", codecs: [.hevc, .h264], maxDimension: 2732, maxFPS: 120,
          streamID: 0xDEAD_BEEF_0123, window: 4711)),
      .hello(Hello(role: .viewer, deviceName: "remote-cli", codecs: [.hevc], tokenProof: Data([1, 2, 3]), needsCode: true, commitment: Data([4, 5]), deviceProof: DeviceProof(publicKey: Data([6]), signature: Data([7])), paused: true)),
      .streamSettings(StreamSettings(maxDimension: 1920, maxBitrate: 12_000_000, fps: 30, codec: .h264)),
      .streamSettings(.automatic),
      .screen(maxDimension: 2853),
      .viewport(NormalizedRect(x: 0.2, y: 0.4, width: 0.6, height: 0.2)),
      .viewport(.none),
      .listWindows,
      .windows([WindowInfo(id: 9, app: "Safari", title: "YouTube", width: 1484, height: 1039)]),
      .selectWindow(9),
      .inputMode(.localMouse),
      .inputMode(.background),
      .pairing(.commit(Data(repeating: 7, count: 32))),
      .pairing(.reveal(Data(repeating: 9, count: 32))),
      .pairing(.codeNeeded),
      .pairing(.hostProof(DeviceProof(publicKey: Data([1, 2]), signature: Data([3, 4])))),
      .pairing(.approved(grant: .fullControl, tokenProof: Data())),
      .pairing(.approved(grant: .viewOnly, tokenProof: Data([9, 8]))),
      .pairing(.approved(grant: Grant(view: true, input: false, jobs: true, unattended: false, expires: 1_900_000_000), tokenProof: Data())),
      .pairing(.grantChanged(.viewOnly)),
      .pairing(.viewerConfirmed),
      .pairing(.denied),
      .streamStarted(StreamInfo(codec: .hevc, width: 2560, height: 1600, fps: 60, bitrate: 20_000_000)),
      .streamStarted(
        StreamInfo(
          codec: .h264, width: 1280, height: 800, fps: 30, bitrate: 8_000_000, sourceWidth: 1484, sourceHeight: 1039,
          window: 9, title: "YouTube")),
      .requestKeyframe,
      .ackLTR(0xDEAD_BEEF),
      .nack([NackEntry(frame: 7, block: 0, shards: [1, 4]), NackEntry(frame: 8, block: NackEntry.wholeFrame)]),
      .lossReport(LossReport(expectedShards: 2400, receivedShards: 2310, repairedFrames: 12, lostFrames: 1, roundTripMs: 23, queueDelayMs: 7)),
      .links(HostLinks(port: 47_990, addresses: ["fe80::4c0:5295:f203:29b7", "fe80::1"])),
      .input(.pointerMove(x: 0.25, y: 0.75)),
      .input(.pointerButton(.right, down: true, x: 0.5, y: 0.5, clicks: 2)),
      .input(.scroll(dx: -3.5, dy: 12, continuous: true)),
      .input(.scroll(dx: 0.25, dy: -7.5, continuous: true, phase: .momentum)),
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
    // Frame 1 is given up once its time is out; frames 2 and 3 can't be decoded without it.
    for p in MediaPacket.packetize(frame(3, key: false, size: 3000), maxDatagramSize: 1200) { a.receive(p, now: 200_000) }
    // One frame lost; every frame that completes while waiting repeats the keyframe request.
    #expect(a.lostFrames == 1)
    #expect(sink.losses >= 1)
    #expect(sink.frames.map(\.index) == [0])
    let f4 = frame(4, key: true, size: 3000)
    for p in MediaPacket.packetize(f4, maxDatagramSize: 1200) { a.receive(p, now: 200_001) }
    #expect(sink.frames.map(\.index) == [0, 4])
  }

  @Test func timeoutCountsAsLoss() {
    let (a, sink) = assembler()
    for p in MediaPacket.packetize(frame(0, key: true, size: 100), maxDatagramSize: 1200) { a.receive(p, now: 0) }
    var f1 = MediaPacket.packetize(frame(1, key: false, size: 3000), maxDatagramSize: 1200)
    f1.removeLast()
    for p in f1 { a.receive(p, now: 10) }
    for p in MediaPacket.packetize(frame(2, key: false, size: 100), maxDatagramSize: 1200) { a.receive(p, now: 200_000) }
    #expect(sink.losses >= 1)
  }

  @Test func ignoresDuplicates() {
    let (a, sink) = assembler()
    let packets = MediaPacket.packetize(frame(0, key: true, size: 2000), maxDatagramSize: 1200)
    for p in packets + packets { a.receive(p, now: 0) }
    #expect(sink.frames.count == 1)
  }
}

@Suite struct FECTests {
  func shards(_ k: Int, size: Int, seed: Int) -> [[UInt8]] {
    (0..<k).map { i in (0..<size).map { UInt8(truncatingIfNeeded: ($0 &* 131) ^ (i &* 7919) ^ seed) } }
  }

  @Test func rebuildsFromAnyKShards() {
    var rng = SystemRandomNumberGenerator()
    for (k, m) in [(1, 1), (5, 2), (10, 4), (64, 13), (200, 55)] {
      let data = shards(k, size: 97, seed: k)
      let all = data + ReedSolomon.parity(for: data, count: m)
      var received: [[UInt8]?] = all
      for i in Array(all.indices).shuffled(using: &rng).prefix(m) { received[i] = nil }
      #expect(ReedSolomon.reconstruct(received, dataCount: k) == data)
      var tooFew = received
      if let first = tooFew.firstIndex(where: { $0 != nil }) { tooFew[first] = nil }
      #expect(ReedSolomon.reconstruct(tooFew, dataCount: k) == nil)
    }
  }

  @Test func repairsLostShardsOfAFrame() {
    let (a, sink) = FrameAssemblerTests().assembler()
    let f = FrameAssemblerTests().frame(0, key: true, size: 20_000)
    var packets = MediaPacket.packetize(f, maxDatagramSize: 1200, parity: 0.25)
    #expect(packets.count == 18 + 5)
    packets.remove(at: 3)
    packets.remove(at: 7)
    packets.remove(at: 0)
    for p in packets { a.receive(p, now: 0) }
    #expect(sink.frames == [f])
    #expect(a.repairedFrames == 1)
    #expect(a.lostFrames == 0)
  }

  @Test func splitsLargeFramesIntoBlocks() {
    let (a, sink) = FrameAssemblerTests().assembler()
    let f = FrameAssemblerTests().frame(0, key: true, size: 300_000)
    let packets = MediaPacket.packetize(f, maxDatagramSize: 1200, parity: 0.1)
    #expect(packets.allSatisfy { $0.count == 1200 })
    // 255 data shards in 4 blocks of 63 or 64, each with 7 parity shards; drop 7 from every block.
    #expect(packets.count == 255 + 4 * 7)
    var byBlock: [UInt8: [Data]] = [:]
    for p in packets { byBlock[p[18], default: []].append(p) }
    let kept = byBlock.keys.sorted().flatMap { Array(byBlock[$0]!.dropFirst(7)) }
    for p in kept.shuffled() { a.receive(p, now: 0) }
    #expect(sink.frames == [f])
  }

  @Test func refreshFrameRecoversWithoutAKeyframe() {
    let (a, sink) = FrameAssemblerTests().assembler()
    let t = FrameAssemblerTests()
    for p in MediaPacket.packetize(t.frame(0, key: true, size: 100), maxDatagramSize: 1200) { a.receive(p, now: 0) }
    var lost = MediaPacket.packetize(t.frame(1, key: false, size: 3000), maxDatagramSize: 1200)
    lost.removeFirst()
    for p in lost { a.receive(p, now: 1) }
    for i in 2...3 as ClosedRange<UInt32> {
      for p in MediaPacket.packetize(t.frame(i, key: false, size: 100), maxDatagramSize: 1200) { a.receive(p, now: 200_000) }
    }
    #expect(a.lostFrames == 1)
    var refresh = t.frame(4, key: false, size: 500)
    refresh.isRefresh = true
    refresh.ltrToken = 9
    for p in MediaPacket.packetize(refresh, maxDatagramSize: 1200) { a.receive(p, now: 200_001) }
    for p in MediaPacket.packetize(t.frame(5, key: false, size: 100), maxDatagramSize: 1200) { a.receive(p, now: 200_002) }
    #expect(sink.frames.map(\.index) == [0, 4, 5])
    #expect(sink.frames[1].ltrToken == 9 && sink.frames[1].isRefresh)
  }

  @Test func parityIsFastEnough() {
    // A 64-shard block with 20% parity, about what one 60 fps frame at 40 Mbps needs.
    let data = shards(64, size: 1177, seed: 1)
    let start = DispatchTime.now().uptimeNanoseconds
    for _ in 0..<20 { _ = ReedSolomon.parity(for: data, count: 13) }
    let perBlock = Double(DispatchTime.now().uptimeNanoseconds - start) / 20 / 1_000_000
    print("parity per 64-shard block: \(perBlock) ms")
    #expect(perBlock < 5)
  }
}

@Suite struct NackTests {
  final class Nacks: @unchecked Sendable {
    var entries: [NackEntry] = []
  }

  @Test func asksForMissingShardsAndCompletesWithTheResend() {
    let (a, sink) = FrameAssemblerTests().assembler()
    let nacks = Nacks()
    a.onNack = { nacks.entries += $0 }
    let t = FrameAssemblerTests()
    for p in MediaPacket.packetize(t.frame(0, key: true, size: 100), maxDatagramSize: 1200) { a.receive(p, now: 0) }
    let f1 = MediaPacket.packetizeBlocks(t.frame(1, key: false, size: 5000), maxDatagramSize: 1200)[0]
    // Five data shards, no parity; two lost.
    for (i, p) in f1.packets.enumerated() where i != 1 && i != 3 { a.receive(p, now: 1) }
    for p in MediaPacket.packetize(t.frame(2, key: false, size: 100), maxDatagramSize: 1200) { a.receive(p, now: 2) }
    #expect(nacks.entries == [NackEntry(frame: 1, block: 0, shards: [1, 3])])
    a.receive(f1.packets[1], now: 3)
    a.receive(f1.packets[3], now: 4)
    #expect(sink.frames.map(\.index) == [0, 1, 2])
    #expect(a.lostFrames == 0 && a.resentFrames == 1)
  }

  @Test func asksForFramesThatNeverArrived() {
    let (a, sink) = FrameAssemblerTests().assembler()
    let nacks = Nacks()
    a.onNack = { nacks.entries += $0 }
    let t = FrameAssemblerTests()
    for p in MediaPacket.packetize(t.frame(0, key: true, size: 100), maxDatagramSize: 1200) { a.receive(p, now: 0) }
    let f1 = MediaPacket.packetize(t.frame(1, key: false, size: 100), maxDatagramSize: 1200)
    for p in MediaPacket.packetize(t.frame(2, key: false, size: 100), maxDatagramSize: 1200) { a.receive(p, now: 2) }
    #expect(nacks.entries == [NackEntry(frame: 1, block: NackEntry.wholeFrame)])
    // Asked again once after the retry interval, then no more.
    for p in MediaPacket.packetize(t.frame(3, key: false, size: 100), maxDatagramSize: 1200) { a.receive(p, now: 50_000) }
    for p in MediaPacket.packetize(t.frame(4, key: false, size: 100), maxDatagramSize: 1200) { a.receive(p, now: 100_000) }
    #expect(nacks.entries.count == 2)
    for p in f1 { a.receive(p, now: 100_001) }
    #expect(sink.frames.map(\.index) == [0, 1, 2, 3, 4])
    #expect(a.lostFrames == 0 && a.resentFrames == 1)
  }
}

@Suite struct RecoveryTests {
  @Test func framesAfterARefreshStillArrivingAreKept() {
    let (a, sink) = FrameAssemblerTests().assembler()
    let t = FrameAssemblerTests()
    for p in MediaPacket.packetize(t.frame(0, key: true, size: 100), maxDatagramSize: 1200) { a.receive(p, now: 0) }
    // Frame 1 loses a shard and times out; the host answers with refresh frame 2, which loses a shard and waits on
    // a resend.
    for p in MediaPacket.packetize(t.frame(1, key: false, size: 3000), maxDatagramSize: 1200).dropFirst() { a.receive(p, now: 1) }
    var refresh = t.frame(2, key: false, size: 5000)
    refresh.isRefresh = true
    let r = MediaPacket.packetize(refresh, maxDatagramSize: 1200)
    for (i, p) in r.enumerated() where i != 2 { a.receive(p, now: 200_000) }
    #expect(a.lostFrames == 1)
    // Frames 3 and 4 complete before the refresh does.
    for i in 3...4 as ClosedRange<UInt32> {
      for p in MediaPacket.packetize(t.frame(i, key: false, size: 100), maxDatagramSize: 1200) { a.receive(p, now: 200_010) }
    }
    a.receive(r[2], now: 200_020)
    #expect(sink.frames.map(\.index) == [0, 2, 3, 4])
    #expect(a.lostFrames == 1)
  }
}

@Suite struct RegionTests {
  @Test func framesCarryTheirRegion() {
    let (a, sink) = FrameAssemblerTests().assembler()
    var f = FrameAssemblerTests().frame(0, key: true, size: 3000)
    f.region = NormalizedRect(x: 0.2, y: 0.4, width: 0.6, height: 0.2)
    for p in MediaPacket.packetize(f, maxDatagramSize: 1200) { a.receive(p, now: 0) }
    #expect(sink.frames == [f])
  }

  @Test func clampingKeepsARegionInside() {
    let r = NormalizedRect(x: 0.9, y: -0.2, width: 0.3, height: 0.01).clamped()
    #expect(r == NormalizedRect(x: 0.7, y: 0, width: 0.3, height: 0.05))
  }
}

@Suite struct DigestTests {
  @Test func sha256MatchesKnownValues() {
    #expect(SHA256Digest.hex(Data()) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    #expect(SHA256Digest.hex(Data("abc".utf8)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    let long = Data(repeating: 0x61, count: 1000)
    #expect(SHA256Digest.hex(long) == "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3")
  }
}

@Test func secretsCompareWhole() {
  let secret = Data((0..<32).map { UInt8($0) })
  #expect(SHA256Digest.constantTimeEqual(secret, secret))
  #expect(SHA256Digest.constantTimeEqual(Data(), Data()))
  var flipped = secret
  flipped[31] ^= 1
  #expect(!SHA256Digest.constantTimeEqual(secret, flipped))
  flipped = secret
  flipped[0] ^= 0x80
  #expect(!SHA256Digest.constantTimeEqual(secret, flipped))
  #expect(!SHA256Digest.constantTimeEqual(secret, secret.prefix(31)))
  #expect(!SHA256Digest.constantTimeEqual(secret, Data()))
}
