#if os(macOS)
import AppKit
import CoreMedia
import CoreVideo
import Foundation
import RemoteCore
import ScreenCaptureKit

/// Exact frames of what a capture source shows, for the agent tools: a second ScreenCaptureKit stream of the same
/// content filter in BGRA at the content's own pixels (the video stream is 4:2:0 and maybe scaled down), each frame
/// stamped with when it reached the screen. With `audio`, the sound of the content's app comes along on the same
/// clock.
public final class SCInspection: NSObject, InspectionSource, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
  private var filter: SCContentFilter
  /// A shared window with its process's menus: the process, and a filter of its windows as they are now. Made afresh
  /// when the capture starts and again whenever the process's windows change while it runs (a menu opens).
  private let processWindows: (pid: Int32, filter: @Sendable () async -> SCContentFilter?)?
  private var watcher: Task<Void, Never>?
  private let pixelWidth: Int
  private let pixelHeight: Int
  private let ignoresShadows: Bool
  /// The part of the filter's content to read (a window's frame on its display), in points; nil: all of it.
  private let sourceRect: CGRect?
  /// For the sound when the filter itself carries none (a single window): the app's audio from the display.
  private let audioApp: (pid: Int32, name: String)?
  private let queue = DispatchQueue(label: "dev.v57.remote.inspection", qos: .userInteractive)
  private let audioQueue = DispatchQueue(label: "dev.v57.remote.inspection.audio", qos: .userInteractive)
  private var streams: [SCStream] = []
  private var onFrame: (@Sendable (PixelFrame) -> Void)?
  /// A shared window's sharing indicator in a frame's pixels (given its width), left out when telling frames that
  /// change from those that repeat (`PixelFrame.quiet`).
  private let sharingIndicator: (@Sendable (Int) -> CGRect?)?
  private var previousFingerprint: UInt64?
  private var onAudio: (@Sendable (AudioChunk) -> Void)?

  init(
    filter: SCContentFilter, pixelWidth: Int, pixelHeight: Int, ignoresShadows: Bool, sourceRect: CGRect? = nil,
    audioApp: (Int32, String)?, sharingIndicator: (@Sendable (Int) -> CGRect?)? = nil,
    processWindows: (pid: Int32, filter: @Sendable () async -> SCContentFilter?)? = nil
  ) {
    self.filter = filter
    self.processWindows = processWindows
    self.sharingIndicator = sharingIndicator
    self.sourceRect = sourceRect
    self.pixelWidth = pixelWidth
    self.pixelHeight = pixelHeight
    self.ignoresShadows = ignoresShadows
    self.audioApp = audioApp
  }

  public var audioSource: String? { audioApp?.name }

  public func start(
    fps: Int, audio: Bool, onFrame: @escaping @Sendable (PixelFrame) -> Void,
    onAudio: @escaping @Sendable (AudioChunk) -> Void
  ) async throws {
    self.onFrame = onFrame
    self.onAudio = onAudio
    let config = SCStreamConfiguration()
    config.width = max(pixelWidth, 2)
    config.height = max(pixelHeight, 2)
    if let sourceRect { config.sourceRect = sourceRect }
    config.pixelFormat = kCVPixelFormatType_32BGRA
    config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(fps, 1)))
    config.queueDepth = 8
    config.showsCursor = false
    config.colorSpaceName = CGColorSpace.sRGB
    if ignoresShadows {
      config.ignoreShadowsSingleWindow = true
      config.ignoreGlobalClipSingleWindow = true
    }
    var windows: [UInt32] = []
    if let processWindows {
      windows = HostWindows.onScreenWindows(of: processWindows.pid).sorted()
      if let fresh = await processWindows.filter() { filter = fresh }
    }
    let stream = SCStream(filter: filter, configuration: config, delegate: self)
    try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
    try await stream.startCapture()
    streams.append(stream)
    if let processWindows {
      // Ten times a second while it runs: a capture that clicks shows the menu the click opens.
      watcher = Task {
        var last = windows
        while !Task.isCancelled {
          try? await Task.sleep(for: .milliseconds(100))
          let now = HostWindows.onScreenWindows(of: processWindows.pid).sorted()
          guard now != last, let fresh = await processWindows.filter() else { continue }
          last = now
          try? await stream.updateContentFilter(fresh)
        }
      }
    }
    if audio, let audioApp {
      // A stream of the app on its display, for the sound only (a single-window filter has none).
      let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
      if let app = content.applications.first(where: { $0.processID == audioApp.pid }),
        let display = content.displays.first
      {
        let audioConfig = SCStreamConfiguration()
        audioConfig.width = 2
        audioConfig.height = 2
        audioConfig.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        audioConfig.capturesAudio = true
        audioConfig.sampleRate = 48_000
        audioConfig.channelCount = 2
        audioConfig.excludesCurrentProcessAudio = true
        let audioStream = SCStream(
          filter: SCContentFilter(display: display, including: [app], exceptingWindows: []),
          configuration: audioConfig, delegate: self)
        try audioStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        try await audioStream.startCapture()
        streams.append(audioStream)
      }
    }
  }

  public func stop() async {
    watcher?.cancel()
    watcher = nil
    for stream in streams { try? await stream.stopCapture() }
    streams = []
  }

  public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
    guard sampleBuffer.isValid else { return }
    if type == .audio {
      if let chunk = Self.audio(sampleBuffer) { onAudio?(chunk) }
      return
    }
    guard type == .screen,
      let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
        as? [[SCStreamFrameInfo: Any]],
      let info = attachments.first,
      let statusRaw = info[.status] as? Int, SCFrameStatus(rawValue: statusRaw) == .complete,
      let image = sampleBuffer.imageBuffer
    else { return }
    let time = (info[.displayTime] as? UInt64).map(Self.clock) ?? Clock.now()
    CVPixelBufferLockBaseAddress(image, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(image) else { return }
    var frame = PixelFrame(
      base: UnsafeRawPointer(base), width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image),
      bytesPerRow: CVPixelBufferGetBytesPerRow(image), time: time)
    // Only while a capture job runs, so the cost of reading the frame back is fine here.
    let fingerprint = PictureFingerprint.of(
      base: frame.base, width: frame.width, height: frame.height, bytesPerRow: frame.bytesPerRow, bytesPerPixel: 4,
      excluding: sharingIndicator?(frame.width))
    frame.quiet = fingerprint == previousFingerprint
    previousFingerprint = fingerprint
    onFrame?(frame)
  }

  /// Mach absolute time on `Clock` (microseconds of uptime).
  static func clock(_ mach: UInt64) -> UInt64 {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return mach * UInt64(info.numer) / UInt64(info.denom) / 1000
  }

  /// A sample buffer of float audio, interleaved, with its time on `Clock`.
  static func audio(_ sampleBuffer: CMSampleBuffer) -> AudioChunk? {
    guard let description = sampleBuffer.formatDescription,
      let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
      asbd.mFormatID == kAudioFormatLinearPCM, asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0,
      asbd.mBitsPerChannel == 32
    else { return nil }
    let frames = CMSampleBufferGetNumSamples(sampleBuffer)
    let channels = Int(asbd.mChannelsPerFrame)
    var samples = [Float](repeating: 0, count: frames * channels)
    var blockBuffer: CMBlockBuffer?
    var listSize = 0
    CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
      sampleBuffer, bufferListSizeNeededOut: &listSize, bufferListOut: nil, bufferListSize: 0,
      blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil)
    let raw = UnsafeMutableRawPointer.allocate(byteCount: listSize, alignment: 16)
    defer { raw.deallocate() }
    let list = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
    guard
      CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
        sampleBuffer, bufferListSizeNeededOut: nil, bufferListOut: list, bufferListSize: listSize,
        blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
        flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, blockBufferOut: &blockBuffer) == noErr
    else { return nil }
    let buffers = UnsafeMutableAudioBufferListPointer(list)
    let interleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
    for (c, buffer) in buffers.enumerated() {
      guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
      if interleaved {
        for i in 0..<min(frames * channels, Int(buffer.mDataByteSize) / 4) { samples[i] = data[i] }
      } else if c < channels {
        for i in 0..<min(frames, Int(buffer.mDataByteSize) / 4) { samples[i * channels + c] = data[i] }
      }
    }
    // Sample buffers carry host time (mach-based, as `Clock`).
    let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
    let now = Clock.now()
    var time = pts.isValid ? UInt64(max(CMTimeGetSeconds(pts), 0) * 1_000_000) : now
    if time > now + 1_000_000 || now > time + 5_000_000 { time = now - UInt64(Double(frames) / asbd.mSampleRate * 1_000_000) }
    return AudioChunk(samples: samples, channels: channels, sampleRate: asbd.mSampleRate, time: time)
  }
}

extension ScreenCaptureSource {
  public func inspection() -> (any InspectionSource)? {
    guard let filter = inspectionFilter else { return nil }
    let size = inspectionPixels
    let front = NSWorkspace.shared.frontmostApplication
    return SCInspection(
      filter: filter, pixelWidth: size.width, pixelHeight: size.height, ignoresShadows: false,
      audioApp: front.map { ($0.processIdentifier, $0.localizedName ?? "the frontmost app") })
  }

  public func elements() -> [UIElement]? {
    guard let geometry, let app = NSWorkspace.shared.frontmostApplication else { return nil }
    return AccessibilityElements.list(
      pid: app.processIdentifier, windowID: nil, origin: CGPoint(x: geometry.x, y: geometry.y))
  }
}

extension WindowCaptureSource {
  public func inspection() -> (any InspectionSource)? {
    guard let filter = inspectionFilter else { return nil }
    let size = inspectionPixels
    return SCInspection(
      filter: filter, pixelWidth: size.width, pixelHeight: size.height, ignoresShadows: placement == .inPlace,
      sourceRect: inspectionRect, audioApp: (window.processID, window.appName),
      sharingIndicator: { [weak self] width in self?.sharingIndicatorPixels(width: width, region: .full) },
      processWindows: placement == .inPlaceWithMenus
        ? (window.processID, { [weak self] in await self?.processWindowsFilter() }) : nil)
  }

  public func elements() -> [UIElement]? {
    guard let geometry else { return nil }
    let origin = CGPoint(x: geometry.x, y: geometry.y)
    return AccessibilityElements.list(
      pid: window.processID, windowID: placement == .virtualDisplay ? nil : window.id, origin: origin,
      overlays: placement == .inPlaceWithMenus
        ? CGRect(origin: origin, size: CGSize(width: geometry.width, height: geometry.height)) : nil)
  }
}
#endif
