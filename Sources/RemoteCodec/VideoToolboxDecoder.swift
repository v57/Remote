#if canImport(VideoToolbox)
import CoreMedia
import CoreVideo
import Foundation
import RemoteCore
import VideoToolbox

/// Hardware decoding to 4:2:0 YCbCr buffers that Metal and AVSampleBufferDisplayLayer can show directly. Starts at a
/// keyframe's parameter sets; anything it can't decode reports `onNeedsKeyframe`.
public final class VideoToolboxDecoder: VideoDecoder, @unchecked Sendable {
  private var session: VTDecompressionSession?
  private var format: CMVideoFormatDescription?
  private var currentSets: [Data] = []
  private let lock = NSLock()
  private let onFrame: @Sendable (VideoFrame) -> Void
  private let onNeedsKeyframe: @Sendable () -> Void

  public init(onFrame: @escaping @Sendable (VideoFrame) -> Void, onNeedsKeyframe: @escaping @Sendable () -> Void) {
    self.onFrame = onFrame
    self.onNeedsKeyframe = onNeedsKeyframe
  }

  deinit { invalidate() }

  public func decode(_ frame: EncodedFrame) {
    lock.lock()
    if frame.isKeyframe, !frame.parameterSets.isEmpty, frame.parameterSets != currentSets {
      makeSession(sets: frame.parameterSets, codec: frame.codec)
    }
    guard let session, let format else {
      lock.unlock()
      remoteLog("decoder", "frame \(frame.index) before any keyframe")
      onNeedsKeyframe()
      return
    }
    lock.unlock()

    guard let sample = Self.sample(frame.data, format: format, time: frame.time) else { return }
    let time = frame.time
    let region = frame.region
    let onFrame = onFrame
    let onNeedsKeyframe = onNeedsKeyframe
    let kind = frame.isKeyframe ? "keyframe" : frame.isRefresh ? "refresh" : "frame"
    let index = frame.index
    let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
      status, _, image, _, _ in
      guard status == noErr, let image else {
        remoteLog("decoder", "\(kind) \(index) failed: \(status)")
        onNeedsKeyframe()
        return
      }
      onFrame(
        VideoFrame(
          image: image, width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image), time: time,
          region: region))
    }
    if status != noErr {
      remoteLog("decoder", "\(kind) \(index) rejected: \(status)")
      onNeedsKeyframe()
    }
  }

  private func makeSession(sets: [Data], codec: VideoCodec) {
    if let session { VTDecompressionSessionInvalidate(session) }
    session = nil
    format = nil
    currentSets = []
    guard let description = Self.formatDescription(sets: sets, codec: codec) else { return }
    let attributes: [CFString: Any] = [
      kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
      kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
      kCVPixelBufferMetalCompatibilityKey: true,
    ]
    let specification: [CFString: Any] = [
      kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true
    ]
    var created: VTDecompressionSession?
    let status = VTDecompressionSessionCreate(
      allocator: nil, formatDescription: description, decoderSpecification: specification as CFDictionary,
      imageBufferAttributes: attributes as CFDictionary, outputCallback: nil, decompressionSessionOut: &created)
    guard status == noErr, let created else { return }
    VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
    session = created
    format = description
    currentSets = sets
  }

  public func invalidate() {
    lock.withLock {
      if let session { VTDecompressionSessionInvalidate(session) }
      session = nil
      format = nil
      currentSets = []
    }
  }

  static func formatDescription(sets: [Data], codec: VideoCodec) -> CMVideoFormatDescription? {
    let buffers = sets.map { [UInt8]($0) }
    var description: CMVideoFormatDescription?
    let sizes = buffers.map(\.count)
    let status: OSStatus = withPointers(buffers) { pointers in
      switch codec {
      case .hevc:
        CMVideoFormatDescriptionCreateFromHEVCParameterSets(
          allocator: nil, parameterSetCount: buffers.count, parameterSetPointers: pointers,
          parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &description)
      case .h264:
        CMVideoFormatDescriptionCreateFromH264ParameterSets(
          allocator: nil, parameterSetCount: buffers.count, parameterSetPointers: pointers,
          parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &description)
      case .av1:
        kCMFormatDescriptionError_InvalidParameter
      }
    }
    return status == noErr ? description : nil
  }

  /// Calls `body` with stable pointers to every buffer.
  static func withPointers<R>(_ buffers: [[UInt8]], _ body: (UnsafePointer<UnsafePointer<UInt8>>) -> R) -> R {
    var copies = buffers.map { buffer -> UnsafeMutablePointer<UInt8> in
      let p = UnsafeMutablePointer<UInt8>.allocate(capacity: max(buffer.count, 1))
      p.initialize(from: buffer, count: buffer.count)
      return p
    }
    defer { copies.forEach { $0.deallocate() } }
    return copies.withUnsafeMutableBufferPointer { list in
      list.baseAddress!.withMemoryRebound(to: UnsafePointer<UInt8>.self, capacity: list.count) { body($0) }
    }
  }

  static func sample(_ data: Data, format: CMVideoFormatDescription, time: UInt64) -> CMSampleBuffer? {
    var block: CMBlockBuffer?
    guard
      CMBlockBufferCreateWithMemoryBlock(
        allocator: nil, memoryBlock: nil, blockLength: data.count, blockAllocator: nil, customBlockSource: nil,
        offsetToData: 0, dataLength: data.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        == kCMBlockBufferNoErr, let block
    else { return nil }
    let copied = data.withUnsafeBytes { raw in
      CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: data.count)
    }
    guard copied == kCMBlockBufferNoErr else { return nil }
    var sample: CMSampleBuffer?
    var timing = CMSampleTimingInfo(
      duration: .invalid, presentationTimeStamp: CMTime(value: CMTimeValue(time), timescale: 1_000_000),
      decodeTimeStamp: .invalid)
    var size = data.count
    guard
      CMSampleBufferCreateReady(
        allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1,
        sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr
    else { return nil }
    return sample
  }
}
#endif
