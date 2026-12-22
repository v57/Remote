#if canImport(QuartzCore)
import AVFoundation
import CoreMedia
import CoreVideo
import QuartzCore
#else
import CoreGraphics
import Observation
#if os(Linux)
import RemoteLinux
#elseif os(Windows)
import RemoteWindows
#elseif os(Android)
import RemoteAndroid
import SwiftUI
#endif
#endif
import Foundation
import RemoteCore

/// Shows decoded frames as they arrive, with no queue. Through Metal with MetalFX upscaling where the GPU has it
/// (`MetalRenderer`), otherwise through an `AVSampleBufferDisplayLayer` with each frame marked to display immediately.
/// `RemoteRenderer` (a default or environment variable, Debug) picks one to compare: `metalfx`, `bilinear` (Metal
/// without MetalFX) or `layer`. On Linux the decoder's BGRA pictures become images `RemoteVideoView` draws
/// (`output`); on Android the decoder draws into `surface` itself, which this places.
nonisolated final class FramePresenter: @unchecked Sendable {
  enum Renderer: String, Sendable {
    case metalFX = "MetalFX"
    case bilinear = "Bilinear"
    case layer = "Display layer"
    case image = "Image"
    case mediaCodec = "MediaCodec"
  }

  let renderer: Renderer
  #if canImport(QuartzCore)
  let layer: CALayer
  private let metal: MetalRenderer?
  private let display: AVSampleBufferDisplayLayer?
  private var format: CMVideoFormatDescription?
  #elseif os(Android)
  /// The native view the picture and its raw input are in, and its window for the decoder.
  @MainActor let surface = AndroidSurface()
  let window = VideoWindow()
  #else
  /// The newest picture, for the view.
  @MainActor let output: VideoOutput
  private var pendingImage: CGImage?
  private var imageScheduled = false
  #endif
  private let lock = NSLock()
  private var size: CGSize = .zero
  /// The whole source's shape (from the stream's info), the part of it on screen (zoom), and the part the latest
  /// frame shows (the host sends what's on screen, a moment after a zoom).
  private var source: CGSize = .zero
  private var shown = NormalizedRect.full
  private var region = NormalizedRect.full
  /// The picture's size or region changed: lay it out again.
  var onSizeChange: (@Sendable (CGSize) -> Void)?
  /// The part on screen changed (a zoom or a pan): the session tells the host.
  var onVisibleChange: (@Sendable (NormalizedRect) -> Void)?
  static let maxZoom = 8.0

  #if os(Android)
  @MainActor init() {
    renderer = .mediaCodec
    let window = window
    surface.onWindow = { window.set($0) }
  }
  #elseif !canImport(QuartzCore)
  @MainActor init() {
    renderer = .image
    output = VideoOutput()
  }
  #else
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
      display.videoGravity = .resize
      layer = display
      self.display = display
      renderer = .layer
    }
    remoteLog("viewer", "renderer: \(renderer.rawValue)")
  }
  #endif

  var videoSize: CGSize { lock.withLock { size } }

  /// The part of the source on screen.
  var visible: NormalizedRect { lock.withLock { shown } }
  var isZoomed: Bool { !visible.isFull }

  /// Where things sit in a view of `bounds`.
  func mapping(in bounds: CGRect) -> VideoMapping {
    lock.withLock {
      VideoMapping(bounds: bounds, sourceSize: source.width > 0 ? source : size, visible: shown, region: region)
    }
  }

  /// The whole source's size, from the stream's info (main thread).
  func setSource(_ newSize: CGSize) {
    let changed = lock.withLock { () -> Bool in
      defer { source = newSize }
      return source != newSize
    }
    if changed { onSizeChange?(newSize) }
  }

  /// Zooms by `factor` keeping the source point under `point` (view coordinates) where it is.
  func zoom(by factor: Double, at point: CGPoint, in bounds: CGRect) {
    let map = mapping(in: bounds)
    let anchor = map.sourcePoint(point)
    let old = map.visible
    let side = min(max(old.width / factor, 1 / Self.maxZoom), 1)
    let ratio = side / old.width
    setVisible(
      NormalizedRect(
        x: anchor.x - (anchor.x - old.x) * ratio, y: anchor.y - (anchor.y - old.y) * ratio, width: side, height: side))
  }

  /// Moves the zoomed-in view by `delta` (view points; the picture follows the fingers).
  func pan(by delta: CGSize, in bounds: CGRect) {
    let map = mapping(in: bounds)
    let base = map.baseRect
    guard base.width > 0, base.height > 0 else { return }
    let v = map.visible
    setVisible(
      NormalizedRect(
        x: v.x - delta.width / base.width * v.width, y: v.y - delta.height / base.height * v.height, width: v.width,
        height: v.height))
  }

  func resetZoom() { setVisible(.full) }

  /// Shows just `rect` of the source.
  func show(_ rect: NormalizedRect) { setVisible(rect) }

  /// Moves the zoomed-in view as little as it takes to keep `point` (0...1 of the source) on screen.
  func reveal(_ point: CGPoint) {
    var v = visible
    guard !v.isFull else { return }
    let margin = v.width * 0.03
    if point.x < v.x + margin { v.x = point.x - margin }
    if point.x > v.x + v.width - margin { v.x = point.x + margin - v.width }
    if point.y < v.y + margin { v.y = point.y - margin }
    if point.y > v.y + v.height - margin { v.y = point.y + margin - v.height }
    if v != visible { setVisible(v) }
  }

  private func setVisible(_ rect: NormalizedRect) {
    let clamped = rect.width >= 0.999 ? NormalizedRect.full : rect.clamped(minimum: 1 / Self.maxZoom)
    let changed = lock.withLock { () -> Bool in
      defer { shown = clamped }
      return shown != clamped
    }
    guard changed else { return }
    onVisibleChange?(clamped)
    onSizeChange?(videoSize)
  }

  #if canImport(QuartzCore)
  /// Whether frames go through MetalFX right now (the picture is smaller than the view).
  var upscales: Bool { metal?.upscales ?? false }

  /// Places the layer in its view (main thread): over the part of the screen the latest frame's region covers (all
  /// of the video's rectangle unless zoomed in), at the screen's pixel density. The view clips what's off screen.
  func layout(in bounds: CGRect, scale: CGFloat) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    let map = mapping(in: bounds)
    let rect = map.rect(for: map.region)
    layer.frame = rect
    if let metal {
      layer.contentsScale = scale
      // A stale whole frame while zoomed in would be many screens big; past twice the view, upscaling adds nothing.
      let cap = max(bounds.width, bounds.height) * scale * 2
      let factor = min(1, cap / max(rect.width * scale, rect.height * scale, 1))
      metal.setOutputSize(
        CGSize(width: (rect.width * scale * factor).rounded(), height: (rect.height * scale * factor).rounded()))
    }
    CATransaction.commit()
  }

  /// Any thread.
  func present(_ frame: VideoFrame) {
    let buffer = frame.image as! CVPixelBuffer
    let changed = lock.withLock { () -> Bool in
      let newSize = CGSize(width: frame.width, height: frame.height)
      defer {
        size = newSize
        region = frame.region
      }
      return newSize != size || frame.region != region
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
  #elseif os(Android)
  var upscales: Bool { false }

  /// Places the picture in the view (main thread), as `layout` does with the layer on Apple platforms.
  @MainActor func layout(in bounds: CGRect) {
    let map = mapping(in: bounds)
    surface.contentFrame = map.rect(for: map.region)
  }

  /// Any thread: the frame is in the surface already.
  func present(_ frame: VideoFrame) {
    let changed = lock.withLock { () -> Bool in
      let newSize = CGSize(width: frame.width, height: frame.height)
      defer {
        size = newSize
        region = frame.region
      }
      return newSize != size || frame.region != region
    }
    if changed { onSizeChange?(CGSize(width: frame.width, height: frame.height)) }
  }
  #else
  var upscales: Bool { false }

  /// Any thread: the decoder's BGRA picture as an image, published on the main queue (a newer one replaces a picture
  /// not shown yet).
  func present(_ frame: VideoFrame) {
    guard let picture = frame.image as? BGRAFrame, let provider = CGDataProvider(data: picture.data),
      let image = CGImage(
        width: picture.width, height: picture.height, bitsPerComponent: 8, bitsPerPixel: 32,
        bytesPerRow: picture.width * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGBitmapInfo(
          rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
        provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    else { return }
    let (changed, schedule) = lock.withLock { () -> (Bool, Bool) in
      let newSize = CGSize(width: frame.width, height: frame.height)
      let changed = newSize != size || frame.region != region
      size = newSize
      region = frame.region
      pendingImage = image
      defer { imageScheduled = true }
      return (changed, !imageScheduled)
    }
    if changed { onSizeChange?(CGSize(width: frame.width, height: frame.height)) }
    guard schedule else { return }
    DispatchQueue.main.async { [self] in
      let image = lock.withLock { () -> CGImage? in
        imageScheduled = false
        defer { pendingImage = nil }
        return pendingImage
      }
      MainActor.assumeIsolated {
        if let image { output.image = image }
        output.generation &+= 1
      }
    }
  }
  #endif
}

#if !canImport(QuartzCore) && !os(Android)
/// The picture the Linux and Windows video view draws.
@MainActor @Observable final class VideoOutput {
  var image: CGImage?
  /// Bumped with each picture and each layout change (zoom, a new region), so the view redraws.
  var generation = 0
}
#endif

/// Where the source sits inside a view: the visible part of it (all of it unless zoomed in) fills the aspect-fit
/// rectangle; a frame showing `region` goes where that region is. Touches and clicks map back to 0...1 of the whole
/// source, whatever the zoom.
nonisolated struct VideoMapping {
  var bounds: CGRect
  var sourceSize: CGSize
  var visible: NormalizedRect = .full
  var region: NormalizedRect = .full

  init(bounds: CGRect, sourceSize: CGSize, visible: NormalizedRect = .full, region: NormalizedRect = .full) {
    self.bounds = bounds
    self.sourceSize = sourceSize
    self.visible = visible.isEmpty ? .full : visible
    self.region = region.isEmpty ? .full : region
  }

  /// The aspect-fit rectangle the visible part fills.
  var baseRect: CGRect {
    guard sourceSize.width > 0, sourceSize.height > 0, bounds.width > 0, bounds.height > 0 else { return bounds }
    let scale = min(bounds.width / sourceSize.width, bounds.height / sourceSize.height)
    let size = CGSize(width: sourceSize.width * scale, height: sourceSize.height * scale)
    return CGRect(
      x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
  }

  /// The whole source on screen (larger than the view when zoomed in).
  var videoRect: CGRect { rect(for: .full) }

  /// Where a part of the source appears on screen.
  func rect(for part: NormalizedRect) -> CGRect {
    let base = baseRect
    return CGRect(
      x: base.minX + (part.x - visible.x) / visible.width * base.width,
      y: base.minY + (part.y - visible.y) / visible.height * base.height,
      width: part.width / visible.width * base.width, height: part.height / visible.height * base.height)
  }

  /// A point in view coordinates (top-left origin) as 0...1 of the whole source.
  func sourcePoint(_ point: CGPoint) -> CGPoint {
    let base = baseRect
    return CGPoint(
      x: visible.x + (point.x - base.minX) / max(base.width, 1) * visible.width,
      y: visible.y + (point.y - base.minY) / max(base.height, 1) * visible.height)
  }

  func normalize(_ point: CGPoint) -> (Float, Float) {
    let p = sourcePoint(point)
    return (Float(min(max(p.x, 0), 1)), Float(min(max(p.y, 0), 1)))
  }
}
