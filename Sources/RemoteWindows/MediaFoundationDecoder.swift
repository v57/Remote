#if os(Windows)
import CRemoteWindows
import Foundation
import RemoteCore

/// A decoded picture: top-down BGRA, `width * 4` bytes a row.
public final class BGRAFrame: @unchecked Sendable {
  public let data: Data
  public let width: Int
  public let height: Int
  public init(data: Data, width: Int, height: Int) {
    self.data = data
    self.width = width
    self.height = height
  }
}

/// H.264 through Media Foundation for the Windows viewer: the host's length-prefixed NAL units become Annex B, with
/// the parameter sets in front of keyframes. Until a recovery point arrives (at the start, after a failed frame),
/// frames are skipped and a keyframe is asked for.
public final class MediaFoundationDecoder: VideoDecoder, @unchecked Sendable {
  private let queue = DispatchQueue(label: "dev.v57.remote.mf-decoder", qos: .userInteractive)
  private var decoder: OpaquePointer?
  private var needsRecovery = true
  private let onFrame: @Sendable (VideoFrame) -> Void
  private let onNeedsKeyframe: @Sendable () -> Void
  fileprivate var current: EncodedFrame?

  /// The codecs this decoder takes (offered in the viewer's hello).
  public static let codecs: [VideoCodec] = [.h264]

  public init(onFrame: @escaping @Sendable (VideoFrame) -> Void, onNeedsKeyframe: @escaping @Sendable () -> Void) {
    self.onFrame = onFrame
    self.onNeedsKeyframe = onNeedsKeyframe
    var status: Int32 = 0
    decoder = rw_decoder_create(&status)
    if decoder == nil { remoteLog("decoder", "no H.264 decoder: 0x\(String(UInt32(bitPattern: status), radix: 16))") }
  }

  deinit { if let decoder { rw_decoder_destroy(decoder) } }

  public func decode(_ frame: EncodedFrame) {
    queue.async { [self] in
      guard let decoder, frame.codec == .h264 else { return }
      if needsRecovery {
        guard frame.isRecoveryPoint else { return onNeedsKeyframe() }
        needsRecovery = false
      }
      var annexB = Data(capacity: frame.data.count + 64)
      let startCode: [UInt8] = [0, 0, 0, 1]
      if frame.isKeyframe {
        for set in frame.parameterSets {
          annexB.append(contentsOf: startCode)
          annexB.append(set)
        }
      }
      // Length-prefixed (4 bytes, big-endian) units to start codes.
      let data = frame.data
      var offset = data.startIndex
      while offset + 4 <= data.endIndex {
        let length = data[offset..<offset + 4].reduce(0) { $0 << 8 | Int($1) }
        offset += 4
        guard length > 0, offset + length <= data.endIndex else { break }
        annexB.append(contentsOf: startCode)
        annexB.append(data[offset..<offset + length])
        offset += length
      }
      current = frame
      let context = Unmanaged.passUnretained(self).toOpaque()
      let status = annexB.withUnsafeBytes { bytes in
        rw_decoder_decode(
          decoder, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, Int64(frame.time) * 10, decodedCallback,
          context)
      }
      current = nil
      if status != 0 {
        remoteLog("decoder", "frame \(frame.index) failed: 0x\(String(UInt32(bitPattern: status), radix: 16))")
        needsRecovery = true
        rw_decoder_flush(decoder)
        onNeedsKeyframe()
      }
    }
  }

  /// On the queue, inside `rw_decoder_decode`.
  fileprivate func decoded(_ bgra: UnsafePointer<UInt8>, width: Int, height: Int) {
    let picture = BGRAFrame(data: Data(bytes: bgra, count: width * height * 4), width: width, height: height)
    onFrame(
      VideoFrame(
        image: picture, width: width, height: height, time: current?.time ?? Clock.now(), region: current?.region ?? .full))
  }

  public func invalidate() {
    queue.async { [self] in
      if let decoder { rw_decoder_destroy(decoder) }
      decoder = nil
    }
  }
}

private let decodedCallback: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<UInt8>?, Int32, Int32, Int64) -> Void = {
  context, bgra, width, height, _ in
  guard let context, let bgra else { return }
  Unmanaged<MediaFoundationDecoder>.fromOpaque(context).takeUnretainedValue()
    .decoded(bgra, width: Int(width), height: Int(height))
}
#endif
