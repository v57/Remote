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
  private var index: UInt32 = 0
  private let onEncoded: @Sendable (EncodedFrame) -> Void
  public private(set) var isLowLatency = false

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
    VTCompressionSessionPrepareToEncodeFrames(session)
    self.session = session
  }

  private func set(_ session: VTCompressionSession, _ key: CFString, _ value: CFTypeRef) {
    VTSessionSetProperty(session, key: key, value: value)
  }

  public func encode(_ frame: VideoFrame, forceKeyframe: Bool) {
    lock.lock()
    if frame.width != settings.width || frame.height != settings.height {
      if let session { VTCompressionSessionInvalidate(session) }
      session = nil
      settings.width = frame.width
      settings.height = frame.height
      try? makeSession()
    }
    guard let session else { lock.unlock(); return }
    index &+= 1
    let frameIndex = index
    let force = forceKeyframe || frameIndex == 1
    lock.unlock()

    let codec = settings.codec
    let properties: CFDictionary? = force ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
    let image = frame.image as! CVPixelBuffer
    let time = frame.time
    VTCompressionSessionEncodeFrame(
      session, imageBuffer: image, presentationTimeStamp: CMTime(value: CMTimeValue(time), timescale: 1_000_000),
      duration: .invalid, frameProperties: properties, infoFlagsOut: nil
    ) { [onEncoded] status, _, sample in
      guard status == noErr, let sample, let encoded = Self.package(sample, index: frameIndex, time: time, codec: codec)
      else { return }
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
    var sets: [Data] = []
    if !notSync, let format = sample.formatDescription { sets = parameterSets(of: format, codec: codec) }
    return EncodedFrame(index: index, time: time, codec: codec, isKeyframe: !notSync, parameterSets: sets, data: data)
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
