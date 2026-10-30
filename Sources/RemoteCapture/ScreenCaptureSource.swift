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
  /// The display in points, its pixels per point, and the region the frames show.
  private var contentSize: CGSize = .zero
  private var pointScale = 2.0
  private var region = NormalizedRect.full
  private var pending: CaptureSettings?
  /// The content filter in use and the display's size in pixels, for `inspection()`.
  private(set) var inspectionFilter: SCContentFilter?
  var inspectionPixels: (width: Int, height: Int) {
    lock.withLock { (Int(contentSize.width * pointScale), Int(contentSize.height * pointScale)) }
  }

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
    pointScale = Double(filter.pointPixelScale)
    contentSize = CGSize(width: display.width, height: display.height)
    let config = configuration(settings)
    lock.withLock { region = settings.region.isEmpty ? .full : settings.region }

    let frame = display.frame
    lock.withLock {
      currentGeometry = CaptureGeometry(
        x: frame.origin.x, y: frame.origin.y, width: frame.width, height: frame.height, displayID: display.displayID,
        pixelScale: pointScale)
      name = "Display \(display.displayID)"
    }
    self.onFrame = onFrame
    inspectionFilter = filter
    let stream = SCStream(filter: filter, configuration: config, delegate: self)
    try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
    try await stream.startCapture()
    self.stream = stream
    // Settings that came while starting (the viewer's zoom and frame rate arrive with its approval).
    let latest = lock.withLock { pending }
    if let latest, latest != settings { await update(latest) }
  }

  public func update(_ settings: CaptureSettings) async {
    lock.withLock { pending = settings }
    guard let stream else { return }  // applied once started
    do {
      try await stream.updateConfiguration(configuration(settings))
      lock.withLock { region = settings.region.isEmpty ? .full : settings.region }
    } catch {
      remoteLog("capture", "couldn't update the display capture: \(error)")
    }
  }

  /// The region of the display (all of it unless the viewer zoomed in) at its pixel size, capped at the longest side
  /// asked for.
  private func configuration(_ settings: CaptureSettings) -> SCStreamConfiguration {
    let region = settings.region.isEmpty ? NormalizedRect.full : settings.region
    let config = SCStreamConfiguration()
    if !region.isFull {
      config.sourceRect = CGRect(
        x: region.x * contentSize.width, y: region.y * contentSize.height, width: region.width * contentSize.width,
        height: region.height * contentSize.height)
    }
    var pixelWidth = region.width * contentSize.width * pointScale
    var pixelHeight = region.height * contentSize.height * pointScale
    let longest = max(pixelWidth, pixelHeight)
    if longest > Double(settings.maxDimension) {
      let factor = Double(settings.maxDimension) / longest
      pixelWidth *= factor
      pixelHeight *= factor
    }
    // Encoders want even dimensions.
    config.width = max(Int(pixelWidth) & ~1, 16)
    config.height = max(Int(pixelHeight) & ~1, 16)
    config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(settings.fps, 1)))
    config.queueDepth = 5
    config.showsCursor = true
    config.colorSpaceName = CGColorSpace.sRGB
    return config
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
      image: image, width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image), time: Clock.now(),
      region: lock.withLock { region })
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
