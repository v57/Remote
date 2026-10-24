import AVFoundation
import CoreMedia
import CoreVideo
import RemoteCore

/// Shows decoded frames as they arrive, with no queue: each frame is marked to display immediately. The layer does
/// colour management, so HDR and wide colour come for free later. (A Metal presenter can replace it behind the same
/// call: Ideas/Remote Capture.md, pacing.)
nonisolated final class FramePresenter: @unchecked Sendable {
  let layer = AVSampleBufferDisplayLayer()
  private let lock = NSLock()
  private var format: CMVideoFormatDescription?
  private var size: CGSize = .zero
  var onSizeChange: (@Sendable (CGSize) -> Void)?

  init() {
    layer.videoGravity = .resizeAspect
  }

  var videoSize: CGSize { lock.withLock { size } }

  /// Any thread.
  func present(_ frame: VideoFrame) {
    let buffer = frame.image as! CVPixelBuffer
    let (description, changed): (CMVideoFormatDescription?, Bool) = lock.withLock {
      if format == nil || !CMVideoFormatDescriptionMatchesImageBuffer(format!, imageBuffer: buffer) {
        var created: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer, formatDescriptionOut: &created)
        format = created
      }
      let newSize = CGSize(width: frame.width, height: frame.height)
      let changed = newSize != size
      size = newSize
      return (format, changed)
    }
    guard let description else { return }
    var timing = CMSampleTimingInfo(
      duration: .invalid, presentationTimeStamp: CMTime(value: CMTimeValue(frame.time), timescale: 1_000_000),
      decodeTimeStamp: .invalid)
    var sample: CMSampleBuffer?
    guard
      CMSampleBufferCreateReadyWithImageBuffer(
        allocator: nil, imageBuffer: buffer, formatDescription: description, sampleTiming: &timing,
        sampleBufferOut: &sample) == noErr, let sample
    else { return }
    if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
      CFArrayGetCount(attachments) > 0
    {
      let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
      CFDictionarySetValue(
        dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
        Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
    }
    let renderer = layer.sampleBufferRenderer
    if renderer.requiresFlushToResumeDecoding || renderer.status == .failed { renderer.flush() }
    renderer.enqueue(sample)
    if changed { onSizeChange?(CGSize(width: frame.width, height: frame.height)) }
  }
}

/// Where the video sits inside a view (aspect fit), to turn touches and clicks into normalized coordinates.
nonisolated struct VideoMapping {
  var bounds: CGRect
  var videoSize: CGSize

  var videoRect: CGRect {
    guard videoSize.width > 0, videoSize.height > 0, bounds.width > 0, bounds.height > 0 else { return bounds }
    let scale = min(bounds.width / videoSize.width, bounds.height / videoSize.height)
    let size = CGSize(width: videoSize.width * scale, height: videoSize.height * scale)
    return CGRect(
      x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
  }

  /// A point in view coordinates (top-left origin) as 0...1 of the video.
  func normalize(_ point: CGPoint) -> (Float, Float) {
    let r = videoRect
    let x = (point.x - r.minX) / max(r.width, 1)
    let y = (point.y - r.minY) / max(r.height, 1)
    return (Float(min(max(x, 0), 1)), Float(min(max(y, 0), 1)))
  }
}
