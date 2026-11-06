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
/// - `inPlaceWithMenus`: the window where it is, as its process's windows on its display cropped to the window's
///   frame, so the app's menus, popovers and sheets over it come along (the kit's menus are panels of their own) while
///   other windows covering it don't. The window has to be on screen; the crop follows it as it moves or resizes (on
///   the display it started on), the window list follows the process's windows as menus open and close, and its
///   other windows show where they overlap it. The windows are listed by process, not by app: ScreenCaptureKit's
///   application filter takes every process with the app's bundle id, so a test copy behind the user's own copy of
///   the app showed theirs.
/// - `virtualDisplay`: the window is un-minimized and moved onto a display only Remote sees, sized for the viewer, and
///   the app's windows on that display are captured: menus, popovers and dialogs come along, while the menu bar,
///   wallpaper and other apps don't, and the user's own screens stay untouched. The window goes back where it was
///   when sharing stops.
public final class WindowCaptureSource: NSObject, CaptureSource, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
  public enum Placement: Sendable {
    case inPlace
    case inPlaceWithMenus
    case virtualDisplay
  }

  public let window: HostWindow
  public let placement: Placement
  public var name: String { window.displayName }
  private let queue = DispatchQueue(label: "dev.v57.remote.window-capture", qos: .userInteractive)
  private let lock = NSLock()
  private var stream: SCStream?
  /// `setPaused`: whether frames are wanted, whether the source is set up (the stream can start), and whether a
  /// call is busy starting or stopping the stream.
  private var paused = false
  private var ready = false
  private var reconciling = false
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
  /// `inPlaceWithMenus`: the window's frame on its display, in the display's points, and the task that follows it.
  private var windowRect: CGRect?
  private var follower: Task<Void, Never>?
  /// `inPlaceWithMenus`: the display the window is on and the process's on-screen windows when the stream's filter
  /// was made.
  private var menusDisplay: SCDisplay?
  private var filteredWindows: [UInt32] = []
  /// The system's window-sharing indicator over the window (global points) and when it was last looked up.
  private var sharingIndicator: CGRect?
  private var sharingIndicatorCheckedAt: UInt64 = 0
  /// The content filter in use and the content's own size in pixels, for `inspection()`.
  private(set) var inspectionFilter: SCContentFilter?
  /// `inPlaceWithMenus`: the part of the display `inspectionFilter` shows that is the window.
  private(set) var inspectionRect: CGRect?
  var inspectionPixels: (width: Int, height: Int) {
    lock.withLock {
      // A window in place may have been resized since it started: its current frame.
      let size = placement != .virtualDisplay ? (currentGeometry.map { CGSize(width: $0.width, height: $0.height) } ?? contentSize) : contentSize
      return (Int(size.width * pointScale), Int(size.height * pointScale))
    }
  }

  /// Resizes the window through Accessibility, keeping its top-left corner (a window on the private display keeps
  /// the display's size).
  public func resize(width: Double, height: Double) async -> Bool {
    guard placement != .virtualDisplay, let mover = WindowMover(processID: window.processID, windowID: window.id) else {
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
  public var geometry: CaptureGeometry? {
    // A window captured in place learns where it is from its frames: while paused, from the window server.
    if placement == .inPlace, lock.withLock({ paused && ready }), let frame = HostWindows.frame(of: window.id) {
      setGeometry(frame, displayID: lock.withLock { currentGeometry?.displayID } ?? CGMainDisplayID())
    }
    return lock.withLock { currentGeometry }
  }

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
    case .inPlaceWithMenus:
      let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
      guard let scWindow = content.windows.first(where: { $0.windowID == window.id }) else {
        throw WindowCaptureError.windowGone
      }
      let frame = scWindow.frame
      func overlap(_ display: SCDisplay) -> Double {
        let part = display.frame.intersection(frame)
        return part.isNull ? 0 : part.width * part.height
      }
      let scDisplay = content.displays.max { overlap($0) < overlap($1) }
      guard let scDisplay, !scDisplay.frame.intersection(frame).isEmpty else { throw WindowCaptureError.windowGone }
      menusDisplay = scDisplay
      let ids = HostWindows.onScreenWindows(of: window.processID).sorted()
      filter = Self.processWindowsFilter(display: scDisplay, processID: window.processID, content: content)
      lock.withLock { filteredWindows = ids }
      pointScale = Double(filter.pointPixelScale)
      lock.withLock {
        windowRect = frame.offsetBy(dx: -scDisplay.frame.minX, dy: -scDisplay.frame.minY)
        contentSize = frame.size
      }
      setGeometry(frame, displayID: scDisplay.displayID)
      follow(displayOrigin: scDisplay.frame.origin)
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
    lock.withLock { region = settings.region.isEmpty ? .full : settings.region }
    inspectionFilter = filter
    inspectionRect = lock.withLock { windowRect }
    let paused = lock.withLock { () -> Bool in
      ready = true
      return self.paused
    }
    if !paused { try await startStream() }
  }

  private func startStream() async throws {
    guard let filter = inspectionFilter else { return }
    let settings = lock.withLock { self.settings }
    let stream = SCStream(filter: filter, configuration: configuration(settings), delegate: self)
    try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
    try await stream.startCapture()
    lock.withLock { self.stream = stream }
    // Settings that came while starting (the viewer's zoom and frame rate arrive with its approval).
    let latest = lock.withLock { self.settings }
    if latest != settings { await update(latest) }
  }

  /// Stops the stream (the screen composes nothing for it) and starts it again; the filter, the geometry and the
  /// window follower stay, so shots, elements and input carry on. Called before `start`, the source starts paused.
  public func setPaused(_ paused: Bool) async {
    let leads = lock.withLock { () -> Bool in
      self.paused = paused
      if reconciling { return false }
      reconciling = true
      return true
    }
    guard leads else { return }  // the call that's busy picks up the new wish
    while true {
      let (wanted, running, ready) = lock.withLock { (self.paused, stream != nil, self.ready) }
      if !ready || wanted != running {
        let settled = lock.withLock { () -> Bool in
          guard self.paused == wanted else { return false }
          reconciling = false
          return true
        }
        if settled { return }
        continue
      }
      if wanted {
        let stream = lock.withLock { () -> SCStream? in
          defer { self.stream = nil }
          return self.stream
        }
        try? await stream?.stopCapture()
        remoteLog("capture", "paused \(name)")
      } else {
        do {
          try await startStream()
          remoteLog("capture", "resumed \(name)")
        } catch {
          remoteLog("capture", "couldn't resume \(name): \(error)")
          lock.withLock { reconciling = false }
          return
        }
      }
    }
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
    let (contentSize, base) = lock.withLock { (contentSize, windowRect) }
    if !region.isFull || base != nil {
      config.sourceRect = CGRect(
        x: (base?.minX ?? 0) + region.x * contentSize.width, y: (base?.minY ?? 0) + region.y * contentSize.height,
        width: region.width * contentSize.width, height: region.height * contentSize.height)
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

  /// `inPlaceWithMenus`: the display with only `processID`'s windows on it.
  static func processWindowsFilter(display: SCDisplay, processID: Int32, content: SCShareableContent)
    -> SCContentFilter
  {
    SCContentFilter(
      display: display, including: content.windows.filter { $0.owningApplication?.processID == processID })
  }

  /// `inPlaceWithMenus`: a filter of the process's windows as they are now, for a stream or a shot starting.
  func processWindowsFilter() async -> SCContentFilter? {
    guard let display = menusDisplay,
      let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    else { return nil }
    return Self.processWindowsFilter(display: display, processID: window.processID, content: content)
  }

  /// `inPlaceWithMenus`: lists the process's windows again when they changed (a menu, popover or sheet opened or
  /// closed), for the stream and later shots.
  private func refilter() async {
    let now = HostWindows.onScreenWindows(of: window.processID).sorted()
    guard now != lock.withLock({ filteredWindows }), let display = menusDisplay,
      let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    else { return }
    let filter = Self.processWindowsFilter(display: display, processID: window.processID, content: content)
    // The window server's list, as compared above (ScreenCaptureKit may leave a window out).
    lock.withLock { filteredWindows = now }
    inspectionFilter = filter
    if let stream = lock.withLock({ stream }) {
      do { try await stream.updateContentFilter(filter) } catch {
        remoteLog("capture", "couldn't update the window list of \(name): \(error)")
      }
    }
  }

  /// `inPlaceWithMenus`: moves the crop with the window and keeps the list of the process's windows current
  /// (checked four times a second).
  private func follow(displayOrigin: CGPoint) {
    follower?.cancel()
    let id = window.id
    follower = Task { [weak self] in
      var last: CGRect?
      while !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(250))
        await self?.refilter()
        guard let self, let frame = HostWindows.frame(of: id), frame != last else { continue }
        let changed = last != nil
        last = frame
        guard changed else { continue }
        self.lock.withLock {
          self.windowRect = frame.offsetBy(dx: -displayOrigin.x, dy: -displayOrigin.y)
          self.contentSize = frame.size
        }
        self.inspectionRect = self.lock.withLock { self.windowRect }
        self.setGeometry(frame, displayID: self.geometry?.displayID ?? CGMainDisplayID())
        await self.update(self.lock.withLock { self.settings })
      }
    }
  }

  public func stop() async {
    follower?.cancel()
    follower = nil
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

  /// The latest frame's content apart from macOS's window-sharing indicator (`PictureFingerprint`).
  public func contentFingerprint() -> UInt64? {
    guard let frame = lock.withLock({ latest }) else { return 0 }
    let image = frame.image as! CVPixelBuffer
    return PictureFingerprint.of(image, excluding: sharingIndicatorPixels(width: frame.width, region: frame.region))
  }

  /// The window-sharing indicator in the pixels of a frame `width` wide that shows `region` of the content (nil
  /// while it isn't there), looked up through Accessibility off the capture queue every 2 seconds.
  func sharingIndicatorPixels(width: Int, region: NormalizedRect) -> CGRect? {
    let now = Clock.now()
    let (geometry, indicator, stale) = lock.withLock { () -> (CaptureGeometry?, CGRect?, Bool) in
      let stale = now - sharingIndicatorCheckedAt > 2_000_000
      if stale { sharingIndicatorCheckedAt = now }
      return (currentGeometry, sharingIndicator, stale)
    }
    if stale {
      let (pid, id) = (window.processID, window.id)
      DispatchQueue.global(qos: .utility).async { [weak self] in
        let found = AccessibilityElements.sharingIndicator(pid: pid, windowID: id)
        self?.lock.withLock { self?.sharingIndicator = found }
      }
    }
    guard let geometry, let indicator, width > 0, region.width > 0 else { return nil }
    let originX = geometry.x + region.x * geometry.width
    let originY = geometry.y + region.y * geometry.height
    let scale = Double(width) / (region.width * geometry.width)
    let area = indicator.insetBy(dx: -4, dy: -4)
    return CGRect(
      x: (area.minX - originX) * scale, y: (area.minY - originY) * scale, width: area.width * scale,
      height: area.height * scale)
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
