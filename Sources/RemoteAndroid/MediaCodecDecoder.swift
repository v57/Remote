#if os(Android)
import CRemoteAndroid
import Foundation
import RemoteCore

/// H.264 and HEVC through MediaCodec for the Android viewer, drawn straight into the video view's window. The host's
/// length-prefixed NAL units become Annex B, with the parameter sets in front of keyframes. Until there is a window and a
/// recovery point (at the start, after a failed frame, in a new window), frames are skipped and a keyframe is asked for.
public final class MediaCodecDecoder: VideoDecoder, @unchecked Sendable {
  /// What `onFrame`'s frames hold: nothing, the picture is in the window already.
  private final class OnScreen {}

  private let queue = DispatchQueue(label: "dev.v57.remote.mediacodec-decoder", qos: .userInteractive)
  private let window: VideoWindow
  private var decoder: OpaquePointer?
  private var codec: VideoCodec?
  /// The parameter sets `decoder` started with: others (a new size) get a new decoder.
  private var parameterSets: [Data] = []
  private var needsRecovery = true
  private var isInvalid = false
  private let onFrame: @Sendable (VideoFrame) -> Void
  private let onNeedsKeyframe: @Sendable () -> Void
  private let onScreen = OnScreen()
  private let lock = NSLock()
  /// The parts of the source the frames in the decoder show, by their time.
  private var regions: [(time: UInt64, region: NormalizedRect)] = []

  /// The codecs this decoder takes (offered in the viewer's hello).
  public static let codecs: [VideoCodec] = [.hevc, .h264]

  public init(
    window: VideoWindow, onFrame: @escaping @Sendable (VideoFrame) -> Void,
    onNeedsKeyframe: @escaping @Sendable () -> Void
  ) {
    self.window = window
    self.onFrame = onFrame
    self.onNeedsKeyframe = onNeedsKeyframe
    window.attach(self)
  }

  deinit { if let decoder { ra_decoder_destroy(decoder) } }

  /// The window came or went: stops drawing into the old one before this returns.
  func windowChanged() {
    queue.sync { stop() }
    onNeedsKeyframe()
  }

  public func decode(_ frame: EncodedFrame) {
    queue.async { [self] in
      guard !isInvalid, Self.codecs.contains(frame.codec) else { return }
      if frame.isKeyframe, codec != frame.codec || parameterSets != frame.parameterSets { stop() }
      if needsRecovery {
        // Only a keyframe starts a new decoder: a refresh refers to a picture the old one had.
        guard decoder == nil ? frame.isKeyframe : frame.isRecoveryPoint else { return onNeedsKeyframe() }
      }
      if decoder == nil { start(frame) }
      guard let decoder else { return }
      needsRecovery = false
      let data = Self.annexB(frame)
      lock.withLock {
        regions.append((frame.time, frame.region))
        if regions.count > 64 { regions.removeFirst() }
      }
      let status = data.withUnsafeBytes {
        ra_decoder_decode(decoder, $0.bindMemory(to: UInt8.self).baseAddress, $0.count, Int64(bitPattern: frame.time))
      }
      if status != 0 {
        remoteLog("decoder", "frame \(frame.index) failed: \(status)")
        stop()
        onNeedsKeyframe()
      }
    }
  }

  public func invalidate() {
    queue.async { [self] in
      isInvalid = true
      stop()
    }
  }

  /// On the queue.
  private func start(_ frame: EncodedFrame) {
    var status: Int32 = 0
    decoder = window.withWindow { window in
      guard let window else { return nil }
      return ra_decoder_create(
        frame.codec == .hevc ? 1 : 0, window, 1920, 1088, shownCallback, Unmanaged.passUnretained(self).toOpaque(), &status)
    }
    codec = frame.codec
    parameterSets = frame.parameterSets
    if status != 0 { remoteLog("decoder", "no \(frame.codec) decoder: \(status)") }
  }

  /// On the queue.
  private func stop() {
    if let decoder { ra_decoder_destroy(decoder) }
    decoder = nil
    needsRecovery = true
    lock.withLock { regions.removeAll() }
  }

  /// On the decoder's output thread.
  fileprivate func shown(time: UInt64, width: Int, height: Int) {
    let region = lock.withLock { () -> NormalizedRect in
      guard let index = regions.firstIndex(where: { $0.time == time }) else { return .full }
      defer { regions.removeSubrange(...index) }
      return regions[index].region
    }
    onFrame(VideoFrame(image: onScreen, width: width, height: height, time: time, region: region))
  }

  /// Length-prefixed (4 bytes, big-endian) units to start codes.
  private static func annexB(_ frame: EncodedFrame) -> Data {
    var annexB = Data(capacity: frame.data.count + 256)
    let startCode: [UInt8] = [0, 0, 0, 1]
    if frame.isKeyframe {
      for set in frame.parameterSets {
        annexB.append(contentsOf: startCode)
        annexB.append(set)
      }
    }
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
    return annexB
  }
}

private let shownCallback: @convention(c) (UnsafeMutableRawPointer?, Int64, Int32, Int32) -> Void = {
  context, time, width, height in
  guard let context else { return }
  Unmanaged<MediaCodecDecoder>.fromOpaque(context).takeUnretainedValue()
    .shown(time: UInt64(bitPattern: time), width: Int(width), height: Int(height))
}
#endif
