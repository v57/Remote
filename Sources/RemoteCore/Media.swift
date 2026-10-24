import Foundation

/// One compressed picture, as the encoder produced it.
public struct EncodedFrame: Sendable, Equatable {
  public var index: UInt32
  /// Host monotonic capture time in microseconds.
  public var time: UInt64
  public var codec: VideoCodec
  public var isKeyframe: Bool
  /// Encoded against a long-term reference the viewer acknowledged instead of the frame before it: decodable after a
  /// loss, like a keyframe but a fraction of its size.
  public var isRefresh: Bool
  /// A long-term reference the viewer should acknowledge once it has decoded this frame.
  public var ltrToken: UInt32?
  /// The part of the source the picture shows.
  public var region: NormalizedRect = .full
  /// Parameter sets (VPS/SPS/PPS, or the AV1 sequence header) on keyframes, so a decoder can start there.
  public var parameterSets: [Data]
  /// The sample data, length-prefixed NAL units as VideoToolbox writes them.
  public var data: Data

  /// Decodable without the frames before it.
  public var isRecoveryPoint: Bool { isKeyframe || isRefresh }

  public init(
    index: UInt32, time: UInt64, codec: VideoCodec, isKeyframe: Bool, isRefresh: Bool = false, ltrToken: UInt32? = nil,
    parameterSets: [Data] = [], data: Data
  ) {
    self.index = index
    self.time = time
    self.codec = codec
    self.isKeyframe = isKeyframe
    self.isRefresh = isRefresh
    self.ltrToken = ltrToken
    self.parameterSets = parameterSets
    self.data = data
  }
}

public enum Clock {
  /// Monotonic microseconds.
  public static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds / 1000 }
}

// MARK: - Datagrams

/// Splits encoded frames into datagrams with forward error correction.
///
/// The frame body (codec, LTR token, parameter sets, data) is cut into equal shards that fill a datagram. Shards are
/// grouped into blocks of at most `maxDataShards`, and each block gets Reed-Solomon parity shards, so any `k` of a
/// block's `k + m` shards rebuild it.
///
/// Header (little-endian, 23 bytes): kind `0x02`, flags (bit 0 keyframe, bit 1 refresh), frame index u32, capture
/// time u64, body length u32, block u8, block count u8, shard u8 (data first, then parity), data shards u8, parity
/// shards u8. The shard size is the datagram's length less the header; how shards split into blocks follows from the
/// body length, so the receiver knows where each block goes.
public enum MediaPacket {
  public static let videoKind: UInt8 = 0x02
  public static let headerSize = 23
  public static let maxDataShards = 64

  /// `parity` is the share of parity shards per block (0.2 adds one parity shard per five data shards, at least one).
  public static func packetize(_ frame: EncodedFrame, maxDatagramSize: Int, parity: Double = 0) -> [Data] {
    packetizeBlocks(frame, maxDatagramSize: maxDatagramSize, parity: parity).flatMap(\.packets)
  }

  /// The same datagrams by block: each block's data shards (`dataCount` of them) then its parity, so the host can
  /// resend what a viewer asks for.
  public static func packetizeBlocks(_ frame: EncodedFrame, maxDatagramSize: Int, parity: Double = 0)
    -> [(dataCount: Int, packets: [Data])]
  {
    let payload = [UInt8](body(of: frame))
    let shardSize = max(1, maxDatagramSize - headerSize)
    let shardCount = max(1, (payload.count + shardSize - 1) / shardSize)
    let blocks = layout(shardCount: shardCount)
    precondition(blocks.count <= 255, "frame too large to packetize")
    var out: [(dataCount: Int, packets: [Data])] = []
    for (b, block) in blocks.enumerated() {
      var packets: [Data] = []
      let data: [[UInt8]] = (block.first..<block.first + block.count).map { shard in
        let start = shard * shardSize
        var piece = Array(payload[min(start, payload.count)..<min(start + shardSize, payload.count)])
        if piece.count < shardSize { piece += [UInt8](repeating: 0, count: shardSize - piece.count) }
        return piece
      }
      // Small frames (most of them) get at least two parity shards: Wi-Fi loses datagrams in short bursts, and one
      // parity shard left a three-datagram frame as likely to vanish as not.
      let least = block.count <= 8 ? 2 : 1
      let m = parity > 0 ? min(255 - block.count, max(least, Int((Double(block.count) * parity).rounded(.up)))) : 0
      let all = data + ReedSolomon.parity(for: data, count: m)
      for (i, shard) in all.enumerated() {
        var w = WireWriter()
        w.u8(videoKind)
        w.u8((frame.isKeyframe ? 1 : 0) | (frame.isRefresh ? 2 : 0))
        w.u32(frame.index)
        w.u64(frame.time)
        w.u32(UInt32(payload.count))
        w.u8(UInt8(b))
        w.u8(UInt8(blocks.count))
        w.u8(UInt8(i))
        w.u8(UInt8(block.count))
        w.u8(UInt8(m))
        w.bytes(Data(shard))
        packets.append(w.data)
      }
      out.append((block.count, packets))
    }
    return out
  }

  /// Shards split as evenly as possible into blocks of at most `maxDataShards`.
  static func layout(shardCount: Int) -> [(first: Int, count: Int)] {
    let blockCount = (shardCount + maxDataShards - 1) / maxDataShards
    let base = shardCount / blockCount
    let extra = shardCount % blockCount
    var first = 0
    return (0..<blockCount).map { b in
      let count = base + (b < extra ? 1 : 0)
      defer { first += count }
      return (first, count)
    }
  }

  static func body(of frame: EncodedFrame) -> Data {
    var body = WireWriter()
    body.u8(frame.codec.rawValue)
    body.u8((frame.ltrToken == nil ? 0 : 1) | (frame.region.isFull ? 0 : 2))
    if let token = frame.ltrToken { body.u32(token) }
    if !frame.region.isFull { body.rect(frame.region) }
    body.u8(UInt8(frame.parameterSets.count))
    for p in frame.parameterSets {
      body.u16(UInt16(p.count))
      body.bytes(p)
    }
    body.bytes(frame.data)
    return body.data
  }

  static func frame(from body: Data, index: UInt32, time: UInt64, flags: UInt8) -> EncodedFrame? {
    var r = WireReader(body)
    guard let raw = try? r.u8(), let codec = VideoCodec(rawValue: raw), let bodyFlags = try? r.u8() else { return nil }
    var token: UInt32?
    if bodyFlags & 1 != 0 { guard let t = try? r.u32() else { return nil }; token = t }
    var region = NormalizedRect.full
    if bodyFlags & 2 != 0 { guard let rect = try? r.rect() else { return nil }; region = rect }
    guard let n = try? r.u8() else { return nil }
    var sets: [Data] = []
    for _ in 0..<n {
      guard let len = try? r.u16(), let p = try? r.bytes(Int(len)) else { return nil }
      sets.append(Data(p))
    }
    var frame = EncodedFrame(
      index: index, time: time, codec: codec, isKeyframe: flags & 1 != 0, isRefresh: flags & 2 != 0, ltrToken: token,
      parameterSets: sets, data: Data(r.rest()))
    frame.region = region
    return frame
  }
}

/// Rebuilds frames from datagrams that may arrive late, reordered or not at all, repairing lost shards from parity.
///
/// A frame is given up when a shard of a frame two or more ahead arrives, or after `timeout`. After a loss only a
/// recovery point (a keyframe, or a refresh frame that references an acknowledged long-term reference) is
/// delivered, since later frames reference the lost one; `onLoss` tells the session to ask for one.
public final class FrameAssembler: @unchecked Sendable {
  // Classes, so a datagram updates its frame in place: as structs in the dictionary every datagram copied the
  // frame's shards, and the iPad fell seconds behind at 20 Mbps.
  final class Block {
    let dataCount: Int
    var shards: [[UInt8]?]
    var received = 0
    var data: [[UInt8]]?
    init(dataCount: Int, shards: [[UInt8]?]) {
      self.dataCount = dataCount
      self.shards = shards
    }
  }

  final class Partial {
    let flags: UInt8
    let time: UInt64
    let length: Int
    var blocks: [Block?]
    let firstSeen: UInt64
    var repaired = false
    var completeBlocks = 0
    var nacks = 0
    var nackedAt: UInt64 = 0
    init(flags: UInt8, time: UInt64, length: Int, blocks: [Block?], firstSeen: UInt64) {
      self.flags = flags
      self.time = time
      self.length = length
      self.blocks = blocks
      self.firstSeen = firstSeen
    }
  }

  private let lock = NSLock()
  private var partials: [UInt32: Partial] = [:]
  /// Complete frames waiting for the frame before them.
  private var completed: [UInt32: (frame: EncodedFrame, at: UInt64)] = [:]
  private var lastDelivered: UInt32?
  private var highestSeen: UInt32?
  private var needsRecovery = true
  public let timeout: UInt64
  public private(set) var lostFrames = 0
  /// Frames that lost shards and were rebuilt from parity.
  public private(set) var repairedFrames = 0
  /// Frames completed with resent shards.
  public private(set) var resentFrames = 0
  /// Frames none of whose shards arrived (a later one did), with when that showed and how often they were asked for.
  private var missing: [UInt32: (since: UInt64, nacks: Int, nackedAt: UInt64)] = [:]
  /// Shards that arrived, and shards of the blocks seen so far (counting their parity), for loss statistics.
  public private(set) var receivedShards = 0
  public private(set) var expectedShards = 0

  public var onFrame: (@Sendable (EncodedFrame) -> Void)?
  /// A frame was lost, or the assembler is still waiting for a recovery point: ask the host for one.
  public var onLoss: (@Sendable () -> Void)?
  /// Shards to ask the host for again.
  public var onNack: (@Sendable ([NackEntry]) -> Void)?

  /// Frames are given up after `timeout`, or once one `patience` frames ahead arrives: long enough for a resend to
  /// arrive over Wi-Fi.
  public let patience: UInt32
  /// How long to wait for a resend before asking again (once).
  public let nackRetry: UInt64

  public init(timeout: UInt64 = 150_000, patience: UInt32 = 6, nackRetry: UInt64 = 40_000) {
    self.timeout = timeout
    self.patience = patience
    self.nackRetry = nackRetry
  }

  /// Feeds one datagram. Returns false when it isn't a video packet.
  @discardableResult
  public func receive(_ datagram: Data, now: UInt64 = Clock.now()) -> Bool {
    var r = WireReader(datagram)
    guard let kind = try? r.u8(), kind == MediaPacket.videoKind,
      let flags = try? r.u8(), let index = try? r.u32(), let time = try? r.u64(), let length = try? r.u32(),
      let block = try? r.u8(), let blockCount = try? r.u8(), let shard = try? r.u8(),
      let dataCount = try? r.u8(), let parityCount = try? r.u8(),
      blockCount > 0, block < blockCount, dataCount > 0, Int(shard) < Int(dataCount) + Int(parityCount)
    else { return false }
    let piece = [UInt8](r.rest())

    lock.lock()
    receivedShards += 1
    if let last = lastDelivered, !isNewer(index, than: last) {
      lock.unlock()
      return true  // late duplicate of something already shown
    }
    // Frames skipped entirely between the highest seen and this one.
    if let previous = highestSeen, isNewer(index, than: previous &+ 1) {
      var f = previous &+ 1
      var count = 0
      while isNewer(index, than: f), count < 16 {
        if partials[f] == nil, completed[f] == nil, !dropped.contains(f), missing[f] == nil { missing[f] = (now, 0, 0) }
        f &+= 1
        count += 1
      }
    }
    let wasMissing = missing.removeValue(forKey: index)
    if highestSeen.map({ isNewer(index, than: $0) }) ?? true { highestSeen = index }
    if completed[index] == nil, !dropped.contains(index) {
      let partial: Partial
      if let existing = partials[index] {
        partial = existing
      } else {
        partial = Partial(
          flags: flags, time: time, length: Int(length), blocks: Array(repeating: nil, count: Int(blockCount)),
          firstSeen: now)
        partial.nacks = wasMissing?.nacks ?? 0  // arriving because it was asked for
        partials[index] = partial
      }
      if partial.blocks.count == Int(blockCount) {
        let b: Block
        if let existing = partial.blocks[Int(block)] {
          b = existing
        } else {
          expectedShards += Int(dataCount) + Int(parityCount)
          b = Block(dataCount: Int(dataCount), shards: Array(repeating: nil, count: Int(dataCount) + Int(parityCount)))
          partial.blocks[Int(block)] = b
        }
        if b.data == nil, b.shards.count == Int(dataCount) + Int(parityCount), b.shards[Int(shard)] == nil {
          b.shards[Int(shard)] = piece
          b.received += 1
          if b.received >= b.dataCount {
            if (0..<b.dataCount).contains(where: { b.shards[$0] == nil }) { partial.repaired = true }
            b.data = ReedSolomon.reconstruct(b.shards, dataCount: b.dataCount)
            b.shards = []
            partial.completeBlocks += 1
          }
        }
        if partial.completeBlocks == partial.blocks.count {
          partials[index] = nil
          // Whole shards at a time (a byte-by-byte join was most of the viewer's time).
          var body = Data(capacity: partial.length + 2048)
          for block in partial.blocks { for shard in block!.data! { body.append(contentsOf: shard) } }
          if body.count > partial.length { body.removeSubrange(partial.length...) }
          if let frame = MediaPacket.frame(from: body, index: index, time: partial.time, flags: partial.flags) {
            completed[index] = (frame, now)
            if partial.repaired { repairedFrames += 1 }
            if partial.nacks > 0 { resentFrames += 1 }
          }
        }
      }
    }
    let nacks = collectNacks(arrived: index, now: now)
    let lost = giveUpOnStalled(now: now)
    let delivered = drain()
    // Frames that complete while waiting for a recovery point are useless, unless a recovery frame before them is
    // still arriving (a big refresh waiting on a resend while the small frames after it complete): those follow on
    // from it. Each useless one repeats the request (the session rate-limits it), so a lost recovery frame doesn't
    // stall the stream; while one is on its way there is nothing to ask for.
    var waiting = false
    if needsRecovery {
      let arriving = partials.filter { $0.value.flags & 3 != 0 }.keys.min(by: { isNewer($1, than: $0) })
      let keeps = { (index: UInt32, frame: EncodedFrame) -> Bool in
        frame.isRecoveryPoint || arriving.map { self.isNewer(index, than: $0) } ?? false
      }
      let before = completed.count
      for (other, entry) in completed where !keeps(other, entry.frame) { drop(other) }
      completed = completed.filter { keeps($0.key, $0.value.frame) }
      waiting = completed.count < before && arriving == nil
    }
    let lossCallback = lost || waiting ? onLoss : nil
    let frameCallback = onFrame
    let nackCallback = nacks.isEmpty || needsRecovery ? nil : onNack
    lock.unlock()

    nackCallback?(nacks)
    lossCallback?()
    for f in delivered { frameCallback?(f) }
    return true
  }

  /// Frames given up on: their late shards must not start them again (or count as expected twice).
  private var dropped: Set<UInt32> = []

  private func drop(_ index: UInt32) {
    dropped.insert(index)
    if dropped.count > 512, let highest = highestSeen {
      dropped = dropped.filter { !isNewer(highest, than: $0 &+ 256) }
    }
  }

  /// Shards to ask for again: of frames older than the one that just arrived (pacing sends frames in order, so their
  /// missing shards aren't coming), and of frames that never showed at all. Each frame is asked for at most twice.
  private func collectNacks(arrived: UInt32, now: UInt64) -> [NackEntry] {
    guard onNack != nil else { return [] }
    var out: [NackEntry] = []
    for (f, p) in partials where isNewer(arrived, than: f) && p.nacks < 2 && (p.nacks == 0 || now - p.nackedAt > nackRetry) {
      for (b, block) in p.blocks.enumerated() {
        guard let block else {
          out.append(NackEntry(frame: f, block: UInt8(b)))
          continue
        }
        guard block.data == nil else { continue }
        let need = block.dataCount - block.received
        let absent = block.shards.indices.filter { block.shards[$0] == nil }.prefix(need)
        out.append(NackEntry(frame: f, block: UInt8(b), shards: absent.map { UInt8($0) }))
      }
      p.nacks += 1
      p.nackedAt = now
    }
    for (f, m) in missing {
      if let last = lastDelivered, !isNewer(f, than: last) {
        missing[f] = nil
      } else if m.nacks < 2, m.nacks == 0 || now - m.nackedAt > nackRetry {
        out.append(NackEntry(frame: f, block: NackEntry.wholeFrame))
        missing[f] = (m.since, m.nacks + 1, now)
      }
    }
    return out
  }

  /// Frames that can no longer complete, and gaps that will never fill, are lost.
  private func giveUpOnStalled(now: UInt64) -> Bool {
    var lost = false
    if let highest = highestSeen {
      for (other, p) in partials where isNewer(highest, than: other &+ patience) || (now > p.firstSeen && now - p.firstSeen > timeout) {
        remoteLog(
          "assembler",
          "gave up on frame \(other) (\(p.blocks.map { b in b.map { "\($0.received)/\($0.dataCount)" } ?? "none" }), \(p.nacks) nacks, highest \(highest), \((now - p.firstSeen) / 1000) ms)")
        partials[other] = nil
        drop(other)
        lost = true
      }
      // The frame after the last shown one never arrived at all.
      if !needsRecovery, let last = lastDelivered {
        let next = last &+ 1
        let since = missing[next]?.since ?? completed[next &+ 1]?.at
        let waiting = since.map { now > $0 && now - $0 > timeout } ?? false
        if partials[next] == nil, completed[next] == nil, isNewer(highest, than: next &+ patience) || waiting {
          remoteLog(
            "assembler",
            "frame \(next) never came (dropped \(dropped.contains(next)), missing \(missing[next].map { "\($0.nacks) nacks" } ?? "no"), highest \(highest))")
          missing[next] = nil
          drop(next)
          lost = true
        }
      }
    }
    if lost {
      lostFrames += 1
      needsRecovery = true
    }
    return lost
  }

  private func drain() -> [EncodedFrame] {
    var out: [EncodedFrame] = []
    // After a loss, the newest complete recovery point resets the chain.
    if needsRecovery || lastDelivered == nil,
      let key = completed.values.map(\.frame).filter(\.isRecoveryPoint).max(by: { isNewer($1.index, than: $0.index) }),
      lastDelivered.map({ isNewer(key.index, than: $0) }) ?? true
    {
      out.append(key)
      lastDelivered = key.index
      needsRecovery = false
      for other in partials.keys where !isNewer(other, than: key.index) { drop(other) }
      completed = completed.filter { isNewer($0.key, than: key.index) }
      partials = partials.filter { isNewer($0.key, than: key.index) }
    }
    // A keyframe further ahead also resets it (the host restarted the picture).
    if !needsRecovery, let last = lastDelivered,
      let key = completed.values.map(\.frame).filter(\.isKeyframe).max(by: { isNewer($1.index, than: $0.index) }),
      isNewer(key.index, than: last &+ 1)
    {
      out.append(key)
      lastDelivered = key.index
      completed = completed.filter { isNewer($0.key, than: key.index) }
      partials = partials.filter { isNewer($0.key, than: key.index) }
    }
    while !needsRecovery, let last = lastDelivered, let next = completed.removeValue(forKey: last &+ 1) {
      out.append(next.frame)
      lastDelivered = next.frame.index
    }
    return out
  }

  /// Deliver nothing more until a recovery point (the decoder failed on a frame, so later ones would fail too).
  public func requireRecovery() {
    lock.withLock { needsRecovery = true }
  }

  /// Forget everything and wait for a keyframe (after a stream restart).
  public func reset() {
    lock.lock()
    partials.removeAll()
    completed.removeAll()
    lastDelivered = nil
    highestSeen = nil
    dropped.removeAll()
    missing.removeAll()
    needsRecovery = true
    lock.unlock()
  }

  private func isNewer(_ a: UInt32, than b: UInt32) -> Bool { Int32(bitPattern: a &- b) > 0 }
}
