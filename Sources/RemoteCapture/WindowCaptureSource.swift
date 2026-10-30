#if os(macOS)
import AppKit
import CoreMedia
import CoreVideo
import Foundation
import RemoteCore
import ScreenCaptureKit

/// One window of another app.
///
/// - `inPlace`: ScreenCaptureKit's single-window capture. The whole window even when it's covered or off-screen, but
///   not its menus or popovers, and nothing while it's minimized.
/// - `virtualDisplay`: the window is un-minimized and moved onto a display only Remote sees, sized for the viewer, and
///   the app's windows on that display are captured: menus, popovers and dialogs come along, while the menu bar,
///   wallpaper and other apps don't, and the user's own screens stay untouched. The window goes back where it was
///   when sharing stops.
public final class WindowCaptureSource: NSObject, CaptureSource, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
  public enum Placement: Sendable {
    case inPlace
    case virtualDisplay
  }

  public let window: HostWindow
  public let placement: Placement
  public var name: String { window.displayName }
  private let queue = DispatchQueue(label: "dev.v57.remote.window-capture", qos: .userInteractive)
  private let lock = NSLock()
  private var stream: SCStream?
  private var latest: VideoFrame?
  private var currentGeometry: CaptureGeometry?
  private var onFrame: (@Sendable (VideoFrame) -> Void)?
  private var display: VirtualDisplay?
  private var mover: WindowMover?
  private var originalFrame: CGRect?
  private var wasMinimized = false
  /// What's captured (the window, or the private display it's on) in points, its pixels per point, the settings in
  /// force and the region the frames show.
  private var contentSize: CGSize = .zero
  private var pointScale = 2.0
  private var settings = CaptureSettings()
  private var region = NormalizedRect.full
  private var ignoresShadows = false
  /// The content filter in use and the content's own size in pixels, for `inspection()`.
  private(set) var inspectionFilter: SCContentFilter?
  var inspectionPixels: (width: Int, height: Int) {
    lock.withLock {
      // A window in place may have been resized since it started: its current frame.
      let size = placement == .inPlace ? (currentGeometry.map { CGSize(width: $0.width, height: $0.height) } ?? contentSize) : contentSize
      return (Int(size.width * pointScale), Int(size.height * pointScale))
    }
  }

  /// Resizes the window through Accessibility, keeping its top-left corner (a window on the private display keeps
  /// the display's size).
  public func resize(width: Double, height: Double) async -> Bool {
    guard placement == .inPlace, let mover = WindowMover(processID: window.processID, windowID: window.id) else {
      return false
    }
    let frame = mover.frame
    mover.move(to: CGRect(x: frame.minX, y: frame.minY, width: width, height: height))
    return true
  }

  public init(window: HostWindow, placement: Placement) {
    self.window = window
    self.placement = placement
  }

  public var lastFrame: VideoFrame? { lock.withLock { latest } }
  public var geometry: CaptureGeometry? { lock.withLock { currentGeometry } }

  public func start(_ settings: CaptureSettings, onFrame: @escaping @Sendable (VideoFrame) -> Void) async throws {
    self.onFrame = onFrame
    lock.withLock { self.settings = settings }
    let filter: SCContentFilter
    switch placement {
    case .inPlace:
      let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
      guard let scWindow = content.windows.first(where: { $0.windowID == window.id }) else {
        throw WindowCaptureError.windowGone
      }
      filter = SCContentFilter(desktopIndependentWindow: scWindow)
      ignoresShadows = true
      pointScale = Double(filter.pointPixelScale)
      contentSize = scWindow.frame.size
      setGeometry(scWindow.frame, displayID: CGMainDisplayID())
    case .virtualDisplay:
      guard let mover = WindowMover(processID: window.processID, windowID: window.id) else {
        throw WindowCaptureError.noAccessibility
      }
      // 16:10 in points, half the viewer's longest side (the display is HiDPI).
      let longest = Double(max(settings.maxDimension, 1280)) / 2
      let display = try VirtualDisplay(pointSize: CGSize(width: longest.rounded(), height: (longest * 10 / 16).rounded()))
      guard await display.waitUntilOnline() else { throw VirtualDisplayError.notOnline }
      self.display = display
      self.mover = mover
      wasMinimized = mover.isMinimized
      if wasMinimized {
        // Un-minimizing activates the window's app; give focus straight back to whatever the user was using.
        let front = NSWorkspace.shared.frontmostApplication
        mover.isMinimized = false
        try? await Task.sleep(for: .milliseconds(400))
        if let front, front.processIdentifier != window.processID,
          NSWorkspace.shared.frontmostApplication?.processIdentifier == window.processID
        {
          front.activate()
        }
      }
      originalFrame = mover.frame
      mover.move(to: display.bounds)
      let scDisplay = try await Self.findDisplay(display.displayID)
      // Only the app's windows on that display (its menus and popovers are its windows too): macOS draws a menu bar
      // on every display, which would show the user's frontmost app, status icons and clock.
      let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
      guard let app = content.applications.first(where: { $0.processID == window.processID }) else {
        throw WindowCaptureError.windowGone
      }
      filter = SCContentFilter(display: scDisplay, including: [app], exceptingWindows: [])
      pointScale = 2
      contentSize = display.pointSize
      setGeometry(display.bounds, displayID: display.displayID)
    }
    let config = configuration(settings)
    lock.withLock { region = settings.region.isEmpty ? .full : settings.region }
    inspectionFilter = filter
    let stream = SCStream(filter: filter, configuration: config, delegate: self)
    try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
    try await stream.startCapture()
    self.stream = stream
    // Settings that came while starting (the viewer's zoom and frame rate arrive with its approval).
    let latest = lock.withLock { self.settings }
    if latest != settings { await update(latest) }
  }

  public func update(_ settings: CaptureSettings) async {
    lock.withLock { self.settings = settings }
    guard let stream else { return }  // applied once started
    do {
      try await stream.updateConfiguration(configuration(settings))
      lock.withLock { region = settings.region.isEmpty ? .full : settings.region }
    } catch {
      remoteLog("capture", "couldn't update the window capture: \(error)")
    }
  }

  /// The stream's configuration: the region of the content (all of it unless the viewer zoomed in) at its pixel
  /// size, capped at the longest side asked for.
  private func configuration(_ settings: CaptureSettings) -> SCStreamConfiguration {
    let config = SCStreamConfiguration()
    let region = settings.region.isEmpty ? NormalizedRect.full : settings.region
    if !region.isFull {
      config.sourceRect = CGRect(
        x: region.x * contentSize.width, y: region.y * contentSize.height, width: region.width * contentSize.width,
        height: region.height * contentSize.height)
    }
    setSize(
      config, width: region.width * contentSize.width * pointScale, height: region.height * contentSize.height * pointScale,
      max: settings.maxDimension)
    if ignoresShadows {
      config.ignoreShadowsSingleWindow = true
      config.ignoreGlobalClipSingleWindow = true
    }
    config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(settings.fps, 1)))
    config.queueDepth = 5
    config.showsCursor = false
    config.colorSpaceName = CGColorSpace.sRGB
    return config
  }

  public func stop() async {
    try? await stream?.stopCapture()
    stream = nil
    if let mover, let originalFrame {
      mover.move(to: originalFrame)
      if wasMinimized { mover.isMinimized = true }
    }
    mover = nil
    display = nil
  }

  private func setSize(_ config: SCStreamConfiguration, width: Double, height: Double, max limit: Int) {
    let factor = min(1, Double(limit) / Swift.max(width, height))
    config.width = Int(width * factor) & ~1
    config.height = Int(height * factor) & ~1
  }

  private func setGeometry(_ frame: CGRect, displayID: CGDirectDisplayID) {
    lock.withLock {
      currentGeometry = CaptureGeometry(
        x: frame.minX, y: frame.minY, width: frame.width, height: frame.height, displayID: displayID,
        processID: window.processID, windowID: window.id, pixelScale: pointScale)
    }
  }

  /// ScreenCaptureKit learns about a new display a moment after CoreGraphics does.
  static func findDisplay(_ id: CGDirectDisplayID) async throws -> SCDisplay {
    for _ in 0..<20 {
      let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
      if let display = content.displays.first(where: { $0.displayID == id }) { return display }
      try await Task.sleep(for: .milliseconds(100))
    }
    throw VirtualDisplayError.notOnline
  }

  public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
    guard type == .screen, sampleBuffer.isValid,
      let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
        as? [[SCStreamFrameInfo: Any]],
      let info = attachments.first,
      let statusRaw = info[.status] as? Int, SCFrameStatus(rawValue: statusRaw) == .complete,
      let image = sampleBuffer.imageBuffer
    else { return }
    // A window captured in place can move; its frame on screen comes with every frame.
    if placement == .inPlace, lock.withLock({ region.isFull }), let rectDict = info[.screenRect] as! CFDictionary?,
      let rect = CGRect(dictionaryRepresentation: rectDict), rect.width > 0
    {
      setGeometry(rect, displayID: geometry?.displayID ?? CGMainDisplayID())
    }
    let frame = VideoFrame(
      image: image, width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image), time: Clock.now(),
      region: lock.withLock { region })
    lock.withLock { latest = frame }
    onFrame?(frame)
  }
}

public enum WindowCaptureError: Error, LocalizedError {
  case windowGone
  case noAccessibility

  public var errorDescription: String? {
    switch self {
    case .windowGone: "The window isn't there any more."
    case .noAccessibility: "Remote needs the Accessibility permission to move the window."
    }
  }
}
#endif
