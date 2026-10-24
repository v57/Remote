import AVFoundation
import CoreMedia
import CoreVideo
import QuartzCore
import RemoteCore

/// Shows decoded frames as they arrive, with no queue. Through Metal with MetalFX upscaling where the GPU has it
/// (`MetalRenderer`), otherwise through an `AVSampleBufferDisplayLayer` with each frame marked to display immediately.
/// `RemoteRenderer` (a default or environment variable, Debug) picks one to compare: `metalfx`, `bilinear` (Metal
/// without MetalFX) or `layer`.
nonisolated final class FramePresenter: @unchecked Sendable {
  enum Renderer: String, Sendable {
    case metalFX = "MetalFX"
    case bilinear = "Bilinear"
    case layer = "Display layer"
  }

  let layer: CALayer
  let renderer: Renderer
  private let metal: MetalRenderer?
  private let display: AVSampleBufferDisplayLayer?
  private let lock = NSLock()
  private var format: CMVideoFormatDescription?
  private var size: CGSize = .zero
  var onSizeChange: (@Sendable (CGSize) -> Void)?

  init() {
    let asked = UserDefaults.standard.string(forKey: "RemoteRenderer")
      ?? ProcessInfo.processInfo.environment["RemoteRenderer"]
    let metal: MetalRenderer? =
      switch asked?.lowercased() {
      case "layer": nil
      case "bilinear": MetalRenderer(mode: .bilinear)
      default: MetalRenderer(mode: .metalFX) ?? MetalRenderer(mode: .bilinear)
      }
    self.metal = metal
    if let metal {
      layer = metal.layer
      display = nil
      renderer = metal.mode == .metalFX ? .metalFX : .bilinear
    } else {
      let display = AVSampleBufferDisplayLayer()
      display.videoGravity = .resizeAspect
      layer = display
      self.display = display
      renderer = .layer
    }
    remoteLog("viewer", "renderer: \(renderer.rawValue)")
  }

  var videoSize: CGSize { lock.withLock { size } }

  /// Whether frames go through MetalFX right now (the picture is smaller than the view).
  var upscales: Bool { metal?.upscales ?? false }

  /// Places the layer in its view (main thread): the display layer fills it and fits the video itself; the Metal
  /// layer covers just the video's rectangle, at the screen's pixel density.
  func layout(in bounds: CGRect, scale: CGFloat) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if let metal {
      let rect = VideoMapping(bounds: bounds, videoSize: videoSize).videoRect
      layer.frame = rect
      layer.contentsScale = scale
      metal.setOutputSize(CGSize(width: (rect.width * scale).rounded(), height: (rect.height * scale).rounded()))
    } else {
      layer.frame = bounds
    }
    CATransaction.commit()
  }

  /// Any thread.
  func present(_ frame: VideoFrame) {
    let buffer = frame.image as! CVPixelBuffer
    let changed = lock.withLock { () -> Bool in
      let newSize = CGSize(width: frame.width, height: frame.height)
      defer { size = newSize }
      return newSize != size
    }
    if let metal {
      metal.present(buffer)
    } else if let display {
      enqueue(buffer, time: frame.time, into: display)
    }
    if changed { onSizeChange?(CGSize(width: frame.width, height: frame.height)) }
  }

  private func enqueue(_ buffer: CVPixelBuffer, time: UInt64, into display: AVSampleBufferDisplayLayer) {
    let description: CMVideoFormatDescription? = lock.withLock {
      if format == nil || !CMVideoFormatDescriptionMatchesImageBuffer(format!, imageBuffer: buffer) {
        var created: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer, formatDescriptionOut: &created)
        format = created
      }
      return format
    }
    guard let description else { return }
    var timing = CMSampleTimingInfo(
      duration: .invalid, presentationTimeStamp: CMTime(value: CMTimeValue(time), timescale: 1_000_000),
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
    let renderer = display.sampleBufferRenderer
    if renderer.requiresFlushToResumeDecoding || renderer.status == .failed { renderer.flush() }
    renderer.enqueue(sample)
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
