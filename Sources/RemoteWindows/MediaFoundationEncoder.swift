#if os(Windows)
import CRemoteWindows
import Foundation
import RemoteCore

/// H.264 through Media Foundation, turned into what Remote's decoders take: length-prefixed NAL units, with the
/// SPS and PPS on keyframes as parameter sets (Media Foundation writes Annex B with start codes).
public final class MediaFoundationEncoder: VideoEncoder, @unchecked Sendable {
  public private(set) var settings: EncoderSettings
  private var encoder: OpaquePointer?
  private let lock = NSLock()
  private var index: UInt32 = 0
  private let onEncoded: @Sendable (EncodedFrame) -> Void
  /// The frame being encoded, while `rw_encoder_encode` runs (its output comes back synchronously).
  fileprivate var current: (time: UInt64, region: NormalizedRect, request: EncodeRequest)?

  public init(settings: EncoderSettings, onEncoded: @escaping @Sendable (EncodedFrame) -> Void) throws {
    var settings = settings
    settings.codec = .h264
    self.settings = settings
    self.onEncoded = onEncoded
    try makeEncoder()
  }

  deinit { invalidate() }

  private func makeEncoder() throws {
    if let encoder { rw_encoder_destroy(encoder) }
    encoder = nil
    var hardware: Int32 = 0
    var status: Int32 = 0
    guard
      let created = rw_encoder_create(
        Int32(settings.width), Int32(settings.height), Int32(max(settings.fps, 1)), Int32(settings.bitrate), &hardware,
        &status)
    else { throw WindowsError.encoder(status) }
    encoder = created
    index = 0
    remoteLog("encoder", "Media Foundation H.264 \(settings.width)×\(settings.height) \(hardware != 0 ? "hardware" : "software")")
  }

  public func encode(_ frame: VideoFrame, request: EncodeRequest) {
    guard let pixels = frame.image as? NV12Frame else { return }
    lock.lock()
    defer { lock.unlock() }
    if frame.width != settings.width || frame.height != settings.height || encoder == nil {
      settings.width = frame.width
      settings.height = frame.height
      try? makeEncoder()
    }
    guard let encoder else { return }
    index &+= 1
    // A recovery point is a keyframe here (no long-term references).
    let keyframe = request != .normal || index == 1
    current = (frame.time, frame.region, request)
    let context = Unmanaged.passUnretained(self).toOpaque()
    pixels.data.withUnsafeBytes { bytes in
      _ = rw_encoder_encode(
        encoder, bytes.bindMemory(to: UInt8.self).baseAddress, Int64(frame.time) * 10, keyframe ? 1 : 0, encodedCallback,
        context)
    }
    current = nil
  }

  /// Called inside `encode`, under the lock.
  fileprivate func encoded(_ annexB: UnsafeBufferPointer<UInt8>, keyframe: Bool, time: Int64) {
    var sets: [Data] = []
    var body = Data()
    var hasIDR = false
    for nal in Self.units(annexB) {
      guard let header = nal.first else { continue }
      switch header & 0x1F {
      case 7, 8: sets.append(Data(nal))  // SPS, PPS
      case 9: continue  // access unit delimiter
      default:
        if header & 0x1F == 5 { hasIDR = true }
        withUnsafeBytes(of: UInt32(nal.count).bigEndian) { body.append(contentsOf: $0) }
        body.append(contentsOf: nal)
      }
    }
    guard !body.isEmpty else { return }
    let isKey = keyframe || hasIDR
    var frame = EncodedFrame(
      index: index, time: current?.time ?? UInt64(max(time, 0) / 10), codec: .h264, isKeyframe: isKey,
      parameterSets: isKey ? sets : [], data: body)
    frame.region = current?.region ?? .full
    onEncoded(frame)
  }

  /// The NAL units between Annex B start codes (00 00 01 or 00 00 00 01).
  static func units(_ data: UnsafeBufferPointer<UInt8>) -> [ArraySlice<UInt8>] {
    let bytes = Array(data)
    var starts: [(code: Int, payload: Int)] = []
    var i = 0
    while i + 3 <= bytes.count {
      if bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 {
        let code = i > 0 && bytes[i - 1] == 0 ? i - 1 : i
        starts.append((code, i + 3))
        i += 3
      } else {
        i += 1
      }
    }
    return starts.enumerated().map { n, start in
      let end = n + 1 < starts.count ? starts[n + 1].code : bytes.count
      return bytes[start.payload..<end]
    }
  }

  public func acknowledge(ltrToken: UInt32) {}

  public func setBitrate(_ bitrate: Int) {
    lock.withLock {
      settings.bitrate = bitrate
      if let encoder { rw_encoder_set_bitrate(encoder, Int32(bitrate)) }
    }
  }

  public func invalidate() {
    lock.withLock {
      if let encoder { rw_encoder_destroy(encoder) }
      encoder = nil
    }
  }
}

private let encodedCallback: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<UInt8>?, Int, Int32, Int64) -> Void = {
  context, data, length, keyframe, time in
  guard let context, let data else { return }
  Unmanaged<MediaFoundationEncoder>.fromOpaque(context).takeUnretainedValue()
    .encoded(UnsafeBufferPointer(start: data, count: length), keyframe: keyframe != 0, time: time)
}
#endif
