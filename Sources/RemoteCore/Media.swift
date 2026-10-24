import Foundation

/// One compressed picture, as the encoder produced it.
public struct EncodedFrame: Sendable, Equatable {
  public var index: UInt32
  /// Host monotonic capture time in microseconds.
  public var time: UInt64
  public var codec: VideoCodec
  public var isKeyframe: Bool
  /// Parameter sets (VPS/SPS/PPS, or the AV1 sequence header) on keyframes, so a decoder can start there.
  public var parameterSets: [Data]
  /// The sample data, length-prefixed NAL units as VideoToolbox writes them.
  public var data: Data

  public init(index: UInt32, time: UInt64, codec: VideoCodec, isKeyframe: Bool, parameterSets: [Data] = [], data: Data) {
    self.index = index
    self.time = time
    self.codec = codec
    self.isKeyframe = isKeyframe
    self.parameterSets = parameterSets
    self.data = data
  }
}

public enum Clock {
  /// Monotonic microseconds.
  public static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds / 1000 }
}

// MARK: - Datagrams

/// Splits encoded frames into datagrams.
///
/// Header (little-endian, 18 bytes): kind `0x01`, flags (bit 0 keyframe), frame index u32, fragment index u16,
/// fragment count u16, capture time u64. The frame body (codec, parameter sets, data) is split across fragments.
/// Forward error correction slots in here later; today a lost fragment loses the frame.
public enum MediaPacket {
  public static let videoKind: UInt8 = 0x01
  public static let headerSize = 18

  public static func packetize(_ frame: EncodedFrame, maxDatagramSize: Int) -> [Data] {
    var body = WireWriter()
    body.u8(frame.codec.rawValue)
    body.u8(UInt8(frame.parameterSets.count))
    for p in frame.parameterSets {
      body.u16(UInt16(p.count))
      body.bytes(p)
    }
    body.bytes(frame.data)
    let payload = body.data
    let chunk = max(1, maxDatagramSize - headerSize)
    let count = max(1, (payload.count + chunk - 1) / chunk)
    precondition(count <= Int(UInt16.max), "frame too large to packetize")
    var packets: [Data] = []
    packets.reserveCapacity(count)
    for i in 0..<count {
      var w = WireWriter()
      w.u8(videoKind)
      w.u8(frame.isKeyframe ? 1 : 0)
      w.u32(frame.index)
      w.u16(UInt16(i))
      w.u16(UInt16(count))
      w.u64(frame.time)
      let start = payload.startIndex + i * chunk
      w.bytes(payload[start..<min(start + chunk, payload.endIndex)])
      packets.append(w.data)
    }
    return packets
  }
}

/// Rebuilds frames from datagrams that may arrive late, reordered or not at all.
///
/// A frame is given up when a fragment of a frame two or more ahead arrives, or after `timeout`. After a loss only
/// a keyframe is delivered, since later frames reference the lost one; `onLoss` tells the session to ask for one.
public final class FrameAssembler: @unchecked Sendable {
  struct Partial {
    var isKeyframe: Bool
    var time: UInt64
    var fragments: [Data?]
    var received = 0
    var firstSeen: UInt64
  }

  private let lock = NSLock()
  private var partials: [UInt32: Partial] = [:]
  /// Complete frames waiting for the frame before them.
  private var completed: [UInt32: (frame: EncodedFrame, at: UInt64)] = [:]
  private var lastDelivered: UInt32?
  private var highestSeen: UInt32?
  private var needsKeyframe = true
  public let timeout: UInt64
  public private(set) var lostFrames = 0

  public var onFrame: (@Sendable (EncodedFrame) -> Void)?
  /// A frame was lost, or the assembler is still waiting for a keyframe: ask the host for one.
  public var onLoss: (@Sendable () -> Void)?

  public init(timeout: UInt64 = 100_000) { self.timeout = timeout }

  /// Feeds one datagram. Returns false when it isn't a video packet.
  @discardableResult
  public func receive(_ datagram: Data, now: UInt64 = Clock.now()) -> Bool {
    var r = WireReader(datagram)
    guard let kind = try? r.u8(), kind == MediaPacket.videoKind,
      let flags = try? r.u8(), let index = try? r.u32(), let fragment = try? r.u16(),
      let count = try? r.u16(), let time = try? r.u64(), count > 0, fragment < count
    else { return false }
    let piece = r.rest()

    lock.lock()
    if let last = lastDelivered, !isNewer(index, than: last) {
      lock.unlock()
      return true  // late duplicate of something already shown
    }
    if highestSeen.map({ isNewer(index, than: $0) }) ?? true { highestSeen = index }
    var partial = partials[index] ?? Partial(
      isKeyframe: flags & 1 != 0, time: time, fragments: Array(repeating: nil, count: Int(count)), firstSeen: now)
    if completed[index] == nil, partial.fragments.count == Int(count), partial.fragments[Int(fragment)] == nil {
      partial.fragments[Int(fragment)] = piece
      partial.received += 1
      partials[index] = partial
      if partial.received == partial.fragments.count {
        partials[index] = nil
        if let frame = Self.decodeBody(index: index, partial: partial) { completed[index] = (frame, now) }
      }
    }
    let lost = giveUpOnStalled(now: now)
    let delivered = drain()
    // Frames that complete while waiting for a keyframe are useless; each one repeats the request (the session
    // rate-limits it), so a lost keyframe doesn't stall the stream.
    var waiting = false
    if needsKeyframe {
      let before = completed.count
      completed = completed.filter { $0.value.frame.isKeyframe }
      waiting = completed.count < before
    }
    let lossCallback = lost || waiting ? onLoss : nil
    let frameCallback = onFrame
    lock.unlock()

    lossCallback?()
    for f in delivered { frameCallback?(f) }
    return true
  }

  /// Frames that can no longer complete, and gaps that will never fill, are lost.
  private func giveUpOnStalled(now: UInt64) -> Bool {
    var lost = false
    if let highest = highestSeen {
      for (other, p) in partials where isNewer(highest, than: other &+ 1) || (now > p.firstSeen && now - p.firstSeen > timeout) {
        partials[other] = nil
        lost = true
      }
      // The frame after the last shown one never arrived at all.
      if !needsKeyframe, let last = lastDelivered {
        let next = last &+ 1
        let waiting = completed[next &+ 1].map { now > $0.at && now - $0.at > timeout } ?? false
        if partials[next] == nil, completed[next] == nil, isNewer(highest, than: next &+ 1) || waiting {
          lost = true
        }
      }
    }
    if lost {
      lostFrames += 1
      needsKeyframe = true
    }
    return lost
  }

  private func drain() -> [EncodedFrame] {
    var out: [EncodedFrame] = []
    // The newest complete keyframe resets the chain.
    if let key = completed.values.map(\.frame).filter(\.isKeyframe)
      .max(by: { isNewer($1.index, than: $0.index) }),
      lastDelivered.map({ isNewer(key.index, than: $0) }) ?? true
    {
      out.append(key)
      lastDelivered = key.index
      needsKeyframe = false
      completed = completed.filter { isNewer($0.key, than: key.index) }
      partials = partials.filter { isNewer($0.key, than: key.index) }
    }
    while !needsKeyframe, let last = lastDelivered, let next = completed.removeValue(forKey: last &+ 1) {
      out.append(next.frame)
      lastDelivered = next.frame.index
    }
    return out
  }

  /// Forget everything and wait for a keyframe (after a stream restart).
  public func reset() {
    lock.lock()
    partials.removeAll()
    completed.removeAll()
    lastDelivered = nil
    highestSeen = nil
    needsKeyframe = true
    lock.unlock()
  }

  private func isNewer(_ a: UInt32, than b: UInt32) -> Bool { Int32(bitPattern: a &- b) > 0 }

  static func decodeBody(index: UInt32, partial: Partial) -> EncodedFrame? {
    var body = Data()
    for f in partial.fragments { guard let f else { return nil }; body.append(f) }
    var r = WireReader(body)
    guard let raw = try? r.u8(), let codec = VideoCodec(rawValue: raw), let n = try? r.u8() else { return nil }
    var sets: [Data] = []
    for _ in 0..<n {
      guard let len = try? r.u16(), let p = try? r.bytes(Int(len)) else { return nil }
      sets.append(Data(p))
    }
    return EncodedFrame(
      index: index, time: partial.time, codec: codec, isKeyframe: partial.isKeyframe, parameterSets: sets,
      data: Data(r.rest()))
  }
}
