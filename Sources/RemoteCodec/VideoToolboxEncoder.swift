#if canImport(VideoToolbox)
import CoreMedia
import CoreVideo
import Foundation
import RemoteCore
import VideoToolbox

/// Hardware HEVC or H.264 in VideoToolbox's low-latency mode: no frame reordering, no lookahead, a keyframe only
/// when asked (Ideas/Remote Codecs.md). Recreates its session when the frame size changes.
public final class VideoToolboxEncoder: VideoEncoder, @unchecked Sendable {
  public private(set) var settings: EncoderSettings
  private var session: VTCompressionSession?
  private let lock = NSLock()
  /// Frames submitted, and frames that came out (numbered as they come out: rate control may drop a submitted frame,
  /// and a number with no frame left a gap the viewer waited on, gave up on, and recovered from).
  private var index: UInt32 = 0
  nonisolated(unsafe) private var outputIndex: UInt32 = 0
  private let onEncoded: @Sendable (EncodedFrame) -> Void
  public private(set) var isLowLatency = false
  /// Long-term references (Ideas/Remote Codecs.md): the encoder marks some frames for the viewer to acknowledge,
  /// and after a loss encodes a P-frame from an acknowledged one instead of a keyframe.
  public private(set) var usesLTR = false
  /// Tokens the viewer acknowledged since the latest keyframe (a keyframe clears the decoder's references). Its own
  /// lock: VideoToolbox may call the output handler inside the encode call, which holds `lock`.
  private let ackLock = NSLock()
  nonisolated(unsafe) private var acknowledgedTokens: Set<UInt32> = []
  private var acknowledged: Set<UInt32> {
    get { ackLock.withLock { acknowledgedTokens } }
    set { ackLock.withLock { acknowledgedTokens = newValue } }
  }
  private var lastTime: UInt64 = 0

  public init(settings: EncoderSettings, onEncoded: @escaping @Sendable (EncodedFrame) -> Void) throws {
    self.settings = settings
    self.onEncoded = onEncoded
    try makeSession()
  }

  deinit { invalidate() }

  public static func supports(_ codec: VideoCodec) -> Bool { codec == .hevc || codec == .h264 }

  private func makeSession() throws {
    let codecType = settings.codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
    var created: VTCompressionSession?
    var lowLatency: [CFString: Any] = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true]
    if #available(iOS 17.4, *) {
      lowLatency[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder] = true
    }
    var status = VTCompressionSessionCreate(
      allocator: nil, width: Int32(settings.width), height: Int32(settings.height), codecType: codecType,
      encoderSpecification: lowLatency as CFDictionary, imageBufferAttributes: nil, compressedDataAllocator: nil,
      outputCallback: nil, refcon: nil, compressionSessionOut: &created)
    isLowLatency = status == noErr
    if status != noErr {
      status = VTCompressionSessionCreate(
        allocator: nil, width: Int32(settings.width), height: Int32(settings.height), codecType: codecType,
        encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil,
        refcon: nil, compressionSessionOut: &created)
    }
    guard status == noErr, let session = created else { throw CodecError.vt(status) }
    let profile: CFString =
      settings.codec == .hevc
      ? kVTProfileLevel_HEVC_Main_AutoLevel
      : (isLowLatency ? kVTProfileLevel_H264_ConstrainedHigh_AutoLevel : kVTProfileLevel_H264_High_AutoLevel)
    set(session, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
    set(session, kVTCompressionPropertyKey_ProfileLevel, profile)
    set(session, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
    set(session, kVTCompressionPropertyKey_ExpectedFrameRate, settings.fps as CFNumber)
    set(session, kVTCompressionPropertyKey_AverageBitRate, settings.bitrate as CFNumber)
    // Cap bursts at 1.5x the average over a second, so a keyframe can't flood the link.
    let bytesPerSecond = Double(settings.bitrate) / 8 * 1.5
    set(session, kVTCompressionPropertyKey_DataRateLimits, [bytesPerSecond, 1.0] as CFArray)
    if !isLowLatency {
      set(session, kVTCompressionPropertyKey_MaxKeyFrameInterval, Int32.max as CFNumber)
    }
    usesLTR = isLowLatency
      && VTSessionSetProperty(session, key: kVTCompressionPropertyKey_EnableLTR, value: kCFBooleanTrue) == noErr
    acknowledged = []
    VTCompressionSessionPrepareToEncodeFrames(session)
    self.session = session
  }

  private func set(_ session: VTCompressionSession, _ key: CFString, _ value: CFTypeRef) {
    VTSessionSetProperty(session, key: key, value: value)
  }

  private func nextOutputIndex() -> UInt32 {
    ackLock.withLock {
      outputIndex &+= 1
      return outputIndex
    }
  }

  /// Tokens VideoToolbox marked lately, and whether it made an IDR nobody asked for.
  nonisolated(unsafe) private var recentTokens: [UInt32] = []
  nonisolated(unsafe) private var freshSessionNeeded = false

  private func encoded(_ frame: EncodedFrame, forced: Bool) {
    ackLock.withLock {
      if frame.isKeyframe {
        acknowledgedTokens = []
        recentTokens = []
        if !forced { freshSessionNeeded = true }
      }
      if let token = frame.ltrToken {
        recentTokens.append(token)
        if recentTokens.count > 8 { recentTokens.removeFirst() }
      }
    }
  }

  public func acknowledge(ltrToken: UInt32) {
    guard lock.withLock({ usesLTR }) else { return }
    ackLock.withLock { _ = acknowledgedTokens.insert(ltrToken) }
  }

  public func encode(_ frame: VideoFrame, request: EncodeRequest) {
    lock.lock()
    // A refresh only from a reference VideoToolbox likely still holds (one of the last six it marked; it marks one as
    // often as every frame and an acknowledgement takes a round trip, so three was too few and every recovery became
    // a keyframe): otherwise it emits an IDR on its own, and the frames already in its pipeline, encoded against
    // references the IDR cleared, can't be decoded. After an IDR nobody asked for, start over the same way.
    var request = request
    let (recent, unexpectedKeyframe, acked) = ackLock.withLock { () -> (Set<UInt32>, Bool, Set<UInt32>) in
      defer { freshSessionNeeded = false }
      return (Set(recentTokens.suffix(6)), freshSessionNeeded, acknowledgedTokens)
    }
    if request != .normal || unexpectedKeyframe {
      remoteLog(
        "encoder",
        "\(request)\(unexpectedKeyframe ? " after an unrequested IDR" : ""): \(acked.count) acknowledged, \(acked.intersection(recent).count) of them recent")
    }
    if unexpectedKeyframe || (request == .recovery && acked.isDisjoint(with: recent)) { request = .keyframe }
    // A new frame size (the host stepping its resolution with the bitrate) needs a new session, which starts with a
    // keyframe: ask for it, so it isn't taken for one nobody asked for.
    var rebuilt = false
    if frame.width != settings.width || frame.height != settings.height {
      if let session { VTCompressionSessionInvalidate(session) }
      session = nil
      settings.width = frame.width
      settings.height = frame.height
      try? makeSession()
      rebuilt = true
      if index > 0 { request = .keyframe }
    }
    // A keyframe clears the decoder's references, but VideoToolbox keeps treating long-term references acknowledged
    // before it as usable, and the frames after it, and every refresh, failed to decode on the iPad. A fresh session
    // starts without them.
    let wantsKeyframe = request == .keyframe
    if wantsKeyframe, usesLTR, index > 0, !rebuilt, let session {
      VTCompressionSessionInvalidate(session)
      self.session = nil
      try? makeSession()
    }
    guard let session else { lock.unlock(); return }
    index &+= 1
    let frameIndex = index
    var options: [CFString: Any] = [:]
    var refresh = false
    let forced = request == .keyframe || frameIndex == 1
    if forced {
      options[kVTEncodeFrameOptionKey_ForceKeyFrame] = true
    } else if request == .recovery {
      options[kVTEncodeFrameOptionKey_ForceLTRRefresh] = kCFBooleanTrue
      refresh = true
    }
    // Every frame carries the whole current set, so references from before a keyframe drop out of it.
    if usesLTR {
      options[kVTEncodeFrameOptionKey_AcknowledgedLTRTokens] = acknowledged.map { NSNumber(value: $0) }
    }
    // Numbering and submitting under one lock: a recovery request re-encodes the last frame from another thread,
    // and frames numbered in one order but coded in another can't be decoded (every P-frame after a recovery
    // keyframe failed on the iPad). Timestamps only go up, even for the same picture encoded again.
    defer { lock.unlock() }
    let time = max(frame.time, lastTime + 1)
    lastTime = time

    let codec = settings.codec
    let properties: CFDictionary? = options.isEmpty ? nil : options as CFDictionary
    let image = frame.image as! CVPixelBuffer
    let region = frame.region
    VTCompressionSessionEncodeFrame(
      session, imageBuffer: image, presentationTimeStamp: CMTime(value: CMTimeValue(time), timescale: 1_000_000),
      duration: .invalid, frameProperties: properties, infoFlagsOut: nil
    ) { [weak self, onEncoded] status, _, sample in
      guard status == noErr, let sample,
        var encoded = Self.package(sample, index: 0, time: time, codec: codec)
      else { return }
      encoded.index = self?.nextOutputIndex() ?? frameIndex
      encoded.isRefresh = refresh && !encoded.isKeyframe
      encoded.region = region
      self?.encoded(encoded, forced: forced)
      onEncoded(encoded)
    }
  }

  public func setBitrate(_ bitrate: Int) {
    lock.withLock {
      settings.bitrate = bitrate
      if let session {
        set(session, kVTCompressionPropertyKey_AverageBitRate, bitrate as CFNumber)
        set(session, kVTCompressionPropertyKey_DataRateLimits, [Double(bitrate) / 8 * 1.5, 1.0] as CFArray)
      }
    }
  }

  public func invalidate() {
    lock.withLock {
      if let session { VTCompressionSessionInvalidate(session) }
      session = nil
    }
  }

  static func package(_ sample: CMSampleBuffer, index: UInt32, time: UInt64, codec: VideoCodec) -> EncodedFrame? {
    guard let block = sample.dataBuffer else { return nil }
    let length = CMBlockBufferGetDataLength(block)
    var data = Data(count: length)
    let copied = data.withUnsafeMutableBytes { raw in
      CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
    }
    guard copied == kCMBlockBufferNoErr else { return nil }
    let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
    let notSync = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
    let token = (attachments?.first?[kVTSampleAttachmentKey_RequireLTRAcknowledgementToken] as? NSNumber)?.uint32Value
    var sets: [Data] = []
    if !notSync, let format = sample.formatDescription { sets = parameterSets(of: format, codec: codec) }
    return EncodedFrame(
      index: index, time: time, codec: codec, isKeyframe: !notSync, ltrToken: token, parameterSets: sets, data: data)
  }

  static func parameterSets(of format: CMFormatDescription, codec: VideoCodec) -> [Data] {
    var count = 0
    var sets: [Data] = []
    let get: (Int, UnsafeMutablePointer<UnsafePointer<UInt8>?>, UnsafeMutablePointer<Int>, UnsafeMutablePointer<Int>?)
      -> OSStatus = { i, pointer, size, total in
        codec == .hevc
          ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
            format, parameterSetIndex: i, parameterSetPointerOut: pointer, parameterSetSizeOut: size,
            parameterSetCountOut: total, nalUnitHeaderLengthOut: nil)
          : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format, parameterSetIndex: i, parameterSetPointerOut: pointer, parameterSetSizeOut: size,
            parameterSetCountOut: total, nalUnitHeaderLengthOut: nil)
      }
    var pointer: UnsafePointer<UInt8>?
    var size = 0
    guard get(0, &pointer, &size, &count) == noErr else { return [] }
    for i in 0..<count {
      guard get(i, &pointer, &size, nil) == noErr, let pointer else { continue }
      sets.append(Data(bytes: pointer, count: size))
    }
    return sets
  }
}

public enum CodecError: Error, Equatable {
  case vt(OSStatus)
  case unsupported
}
#endif
