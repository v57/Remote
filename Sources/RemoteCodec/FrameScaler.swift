#if canImport(VideoToolbox)
import CoreVideo
import Foundation
import RemoteCore
import VideoToolbox

/// Scales captured frames down on the GPU with VideoToolbox's pixel transfer, into 4:2:0 YCbCr buffers the encoder
/// takes as they are. The host sends a smaller picture when the link's bitrate is too low for a sharp full-size one,
/// and the viewer upscales it (MetalFX). Any source works this way, and a change takes effect on the next frame,
/// without restarting the capture.
public final class FrameScaler: @unchecked Sendable {
  private let lock = NSLock()
  private var session: VTPixelTransferSession?
  private var pool: CVPixelBufferPool?
  private var poolSize: (width: Int, height: Int) = (0, 0)

  public init() {}

  /// `frame` at `width`×`height`, or `frame` itself when it's that size already (or the transfer fails).
  public func scale(_ frame: VideoFrame, width: Int, height: Int) -> VideoFrame {
    guard frame.width != width || frame.height != height else { return frame }
    let source = frame.image as! CVPixelBuffer
    return lock.withLock { () -> VideoFrame in
      guard let session = makeSession(), let pool = makePool(width: width, height: height) else { return frame }
      var output: CVPixelBuffer?
      guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output) == kCVReturnSuccess, let output,
        VTPixelTransferSessionTransferImage(session, from: source, to: output) == noErr
      else { return frame }
      return VideoFrame(image: output, width: width, height: height, time: frame.time, region: frame.region)
    }
  }

  private func makeSession() -> VTPixelTransferSession? {
    if let session { return session }
    var created: VTPixelTransferSession?
    guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &created) == noErr, let created else {
      return nil
    }
    // Averaging keeps thin text strokes when shrinking (decimating drops whole rows of them).
    VTSessionSetProperty(
      created, key: kVTPixelTransferPropertyKey_DownsamplingMode, value: kVTDownsamplingMode_Average)
    VTSessionSetProperty(
      created, key: kVTPixelTransferPropertyKey_DestinationYCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
    VTSessionSetProperty(
      created, key: kVTPixelTransferPropertyKey_DestinationColorPrimaries,
      value: kCVImageBufferColorPrimaries_ITU_R_709_2)
    VTSessionSetProperty(
      created, key: kVTPixelTransferPropertyKey_DestinationTransferFunction,
      value: kCVImageBufferTransferFunction_ITU_R_709_2)
    session = created
    return created
  }

  private func makePool(width: Int, height: Int) -> CVPixelBufferPool? {
    if let pool, poolSize == (width, height) { return pool }
    let attributes: [CFString: Any] = [
      kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
      kCVPixelBufferWidthKey: width,
      kCVPixelBufferHeightKey: height,
      kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
    ]
    var created: CVPixelBufferPool?
    CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &created)
    pool = created
    poolSize = (width, height)
    return created
  }

  public func invalidate() {
    lock.withLock {
      if let session { VTPixelTransferSessionInvalidate(session) }
      session = nil
      pool = nil
    }
  }
}
#endif
