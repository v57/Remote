#if os(macOS)
import CoreMedia
import CoreVideo
import Foundation
import RemoteCore
import ScreenCaptureKit

/// A whole display through ScreenCaptureKit, delivered as 4:2:0 YCbCr so the encoder needs no colour conversion
/// (BGRA into the low-latency encoder backs up at 4K: Ideas/Remote Codecs.md).
public final class ScreenCaptureSource: NSObject, CaptureSource, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
  public private(set) var name = "Display"
  private let displayID: CGDirectDisplayID?
  private let queue = DispatchQueue(label: "dev.v57.remote.capture", qos: .userInteractive)
  private var stream: SCStream?
  private let lock = NSLock()
  private var latest: VideoFrame?
  private var currentGeometry: CaptureGeometry?
  private var onFrame: (@Sendable (VideoFrame) -> Void)?
  public var onStop: (@Sendable (Error?) -> Void)?

  /// `displayID` nil captures the main display.
  public init(displayID: CGDirectDisplayID? = nil) {
    self.displayID = displayID
  }

  public var lastFrame: VideoFrame? { lock.withLock { latest } }
  public var geometry: CaptureGeometry? { lock.withLock { currentGeometry } }

  public func start(_ settings: CaptureSettings, onFrame: @escaping @Sendable (VideoFrame) -> Void) async throws {
    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    let wanted = displayID ?? CGMainDisplayID()
    guard let display = content.displays.first(where: { $0.displayID == wanted }) ?? content.displays.first else {
      throw CaptureError.noDisplay
    }
    let filter = SCContentFilter(display: display, excludingWindows: [])
    let scale = Double(filter.pointPixelScale)
    var pixelWidth = Double(display.width) * scale
    var pixelHeight = Double(display.height) * scale
    let longest = max(pixelWidth, pixelHeight)
    if longest > Double(settings.maxDimension) {
      let factor = Double(settings.maxDimension) / longest
      pixelWidth *= factor
      pixelHeight *= factor
    }
    let config = SCStreamConfiguration()
    // Encoders want even dimensions.
    config.width = Int(pixelWidth) & ~1
    config.height = Int(pixelHeight) & ~1
    config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(settings.fps, 1)))
    config.queueDepth = 5
    config.showsCursor = true
    config.colorSpaceName = CGColorSpace.sRGB

    let frame = display.frame
    lock.withLock {
      currentGeometry = CaptureGeometry(
        x: frame.origin.x, y: frame.origin.y, width: frame.width, height: frame.height, displayID: display.displayID)
      name = "Display \(display.displayID)"
    }
    self.onFrame = onFrame
    let stream = SCStream(filter: filter, configuration: config, delegate: self)
    try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
    try await stream.startCapture()
    self.stream = stream
  }

  public func stop() async {
    try? await stream?.stopCapture()
    stream = nil
  }

  public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
    guard type == .screen, sampleBuffer.isValid,
      let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
        as? [[SCStreamFrameInfo: Any]],
      let statusRaw = attachments.first?[.status] as? Int,
      SCFrameStatus(rawValue: statusRaw) == .complete,
      let image = sampleBuffer.imageBuffer
    else { return }
    let frame = VideoFrame(
      image: image, width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image), time: Clock.now())
    lock.withLock { latest = frame }
    onFrame?(frame)
  }

  public func stream(_ stream: SCStream, didStopWithError error: Error) {
    onStop?(error)
  }
}

public enum CaptureError: Error {
  case noDisplay
}
#endif
