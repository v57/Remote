import Foundation

// The layer boundaries. Every implementation (ScreenCaptureKit or a test pattern, VideoToolbox or a pass-through,
// QUIC or a loopback) sits behind one of these, so a session can be assembled from any combination.

/// A rectangle as fractions of the whole source (0...1, top-left origin): the part of a window or display a frame
/// shows when the viewer zoomed in, or the part it looks at.
public struct NormalizedRect: Sendable, Equatable {
  public var x: Double
  public var y: Double
  public var width: Double
  public var height: Double

  public static let full = NormalizedRect(x: 0, y: 0, width: 1, height: 1)
  /// Nothing: the viewer doesn't show the stream (another one is in front), so the host pauses it.
  public static let none = NormalizedRect(x: 0, y: 0, width: 0, height: 0)

  public init(x: Double, y: Double, width: Double, height: Double) {
    self.x = x
    self.y = y
    self.width = width
    self.height = height
  }

  public var isEmpty: Bool { width <= 0 || height <= 0 }
  public var isFull: Bool { self == .full }

  /// Kept inside 0...1, at least `minimum` across.
  public func clamped(minimum: Double = 0.05) -> NormalizedRect {
    guard !isEmpty else { return self }
    let w = min(max(width, minimum), 1)
    let h = min(max(height, minimum), 1)
    return NormalizedRect(x: min(max(x, 0), 1 - w), y: min(max(y, 0), 1 - h), width: w, height: h)
  }
}

/// A captured or decoded picture. `image` is the platform's surface: a `CVPixelBuffer` on Apple platforms.
public struct VideoFrame: @unchecked Sendable {
  public let image: AnyObject
  public let width: Int
  public let height: Int
  /// Host monotonic time in microseconds when the frame was captured.
  public let time: UInt64
  /// The part of the source it shows (all of it unless the viewer zoomed in).
  public var region: NormalizedRect

  public init(image: AnyObject, width: Int, height: Int, time: UInt64, region: NormalizedRect = .full) {
    self.image = image
    self.width = width
    self.height = height
    self.time = time
    self.region = region
  }
}

/// What the viewer's normalized pointer coordinates map onto on the host.
public struct CaptureGeometry: Sendable, Equatable {
  /// The captured area in the host's global coordinates (points on macOS, top-left origin).
  public var x: Double
  public var y: Double
  public var width: Double
  public var height: Double
  /// The display it belongs to, for the injector.
  public var displayID: UInt32
  /// For a shared window: the process that owns it and the window, so input goes to that app alone instead of the
  /// shared seat (Ideas/Remote Input.md, background ladder).
  public var processID: Int32?
  public var windowID: UInt32?
  /// The content's pixels per point (2 on a Retina display).
  public var pixelScale: Double

  public init(
    x: Double, y: Double, width: Double, height: Double, displayID: UInt32, processID: Int32? = nil,
    windowID: UInt32? = nil, pixelScale: Double = 1
  ) {
    self.x = x
    self.y = y
    self.width = width
    self.height = height
    self.displayID = displayID
    self.processID = processID
    self.windowID = windowID
    self.pixelScale = pixelScale
  }

  /// A normalized viewer point in host coordinates.
  public func point(x nx: Float, y ny: Float) -> (x: Double, y: Double) {
    (x + Double(min(max(nx, 0), 1)) * width, y + Double(min(max(ny, 0), 1)) * height)
  }
}

public struct CaptureSettings: Sendable, Equatable {
  public var fps: Int
  /// The longest side of the captured picture in pixels; larger sources are scaled down.
  public var maxDimension: Int
  /// The part of the source to capture, at up to `maxDimension`: zooming in on the viewer sends only what it shows,
  /// at full detail.
  public var region: NormalizedRect

  public init(fps: Int = 60, maxDimension: Int = 2560, region: NormalizedRect = .full) {
    self.fps = fps
    self.maxDimension = maxDimension
    self.region = region
  }
}

public protocol CaptureSource: AnyObject, Sendable {
  var name: String { get }
  /// Starts delivering frames on a background queue. Frames arrive only when the content changes.
  func start(_ settings: CaptureSettings, onFrame: @escaping @Sendable (VideoFrame) -> Void) async throws
  /// Changes the frame rate, size or region while capturing; frames carry the region they show.
  func update(_ settings: CaptureSettings) async
  func stop() async
  /// The most recent frame, re-encoded when the viewer asks for a keyframe while nothing changes.
  var lastFrame: VideoFrame? { get }
  var geometry: CaptureGeometry? { get }
  /// A second capture of the same content for the agent tools: exact pixels at the source's own resolution, and its
  /// sound. Nil where the platform has none yet.
  func inspection() -> (any InspectionSource)?
  /// The shared content's user interface elements (Accessibility), frames relative to the source. Nil: unknown.
  func elements() -> [UIElement]?
  /// Makes the shared window this size in points; false where that isn't possible.
  func resize(width: Double, height: Double) async -> Bool
  /// A hash of the latest frame's content, for waits that need to know whether the picture still changes where the
  /// source keeps making frames of a still picture (the system's own animated decoration over a shared window).
  /// Nil: every frame is a change.
  func contentFingerprint() -> UInt64?
  /// Stops making frames while nobody watches the video and no wait needs them, and starts again; what jobs need
  /// stays (the content's geometry and its inspection). Sources that can't pause keep making frames.
  func setPaused(_ paused: Bool) async
}

extension CaptureSource {
  public func inspection() -> (any InspectionSource)? { nil }
  public func elements() -> [UIElement]? { nil }
  public func resize(width: Double, height: Double) async -> Bool { false }
  public func contentFingerprint() -> UInt64? { nil }
  public func setPaused(_ paused: Bool) async {}
}

/// A source that takes the viewer's input itself instead of the host's injector (the demo pattern).
public protocol InteractiveSource: AnyObject, Sendable {
  func receive(_ event: InputEvent)
}

/// A picture an inspection source hands over: BGRA, 8 bits per channel, valid only during the call (the memory is
/// reused). `time` is when it reached the screen, on `Clock`.
public struct PixelFrame {
  public let base: UnsafeRawPointer
  public let width: Int
  public let height: Int
  public let bytesPerRow: Int
  public let time: UInt64
  /// It repeats the frame before, apart from the system's own window-sharing indicator over a shared window
  /// (`PictureFingerprint`): captures that wait until idle skip these.
  public var quiet = false
  public init(base: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int, time: UInt64) {
    self.base = base
    self.width = width
    self.height = height
    self.bytesPerRow = bytesPerRow
    self.time = time
  }
}

/// Sound the shared content plays: interleaved 32-bit float samples, `time` (on `Clock`) of the first.
public struct AudioChunk: Sendable {
  public var samples: [Float]
  public var channels: Int
  public var sampleRate: Double
  public var time: UInt64
  public init(samples: [Float], channels: Int, sampleRate: Double, time: UInt64) {
    self.samples = samples
    self.channels = channels
    self.sampleRate = sampleRate
    self.time = time
  }
}

/// Exact frames and sound of a capture source, for the agent tools (Ideas/Remote Agents.md). Frames come only when
/// the picture changes; the first comes at once.
public protocol InspectionSource: AnyObject, Sendable {
  /// Frames at up to `fps`, and the sound when `audio` (where there is none, no chunks arrive).
  func start(
    fps: Int, audio: Bool, onFrame: @escaping @Sendable (PixelFrame) -> Void,
    onAudio: @escaping @Sendable (AudioChunk) -> Void
  ) async throws
  func stop() async
  /// Whether `audio` gets the content's sound here, and from where ("Remote Test", "the test pattern").
  var audioSource: String? { get }
  /// The output device and how much later than the capture its sound is heard, when known.
  var outputLatency: (device: String, ms: Double)? { get }
}

extension InspectionSource {
  public var outputLatency: (device: String, ms: Double)? { nil }
}

/// One user interface element of the shared content.
public struct UIElement: Sendable, Equatable, Codable {
  public var role: String
  public var label: String
  public var value: String
  /// Points, relative to the source's top-left corner.
  public var x: Double
  public var y: Double
  public var width: Double
  public var height: Double
  /// Nesting under the window (0: the window's direct children).
  public var depth: Int
  public var enabled: Bool

  public init(
    role: String, label: String, value: String = "", x: Double, y: Double, width: Double, height: Double,
    depth: Int = 0, enabled: Bool = true
  ) {
    self.role = role
    self.label = label
    self.value = value
    self.x = x
    self.y = y
    self.width = width
    self.height = height
    self.depth = depth
    self.enabled = enabled
  }
}

public struct EncoderSettings: Sendable, Equatable {
  public var codec: VideoCodec
  public var width: Int
  public var height: Int
  public var fps: Int
  public var bitrate: Int

  public init(codec: VideoCodec, width: Int, height: Int, fps: Int, bitrate: Int) {
    self.codec = codec
    self.width = width
    self.height = height
    self.fps = fps
    self.bitrate = bitrate
  }
}

/// What the next encoded frame must be.
public enum EncodeRequest: Sendable, Equatable {
  case normal
  case keyframe
  /// Decodable after a loss: references a long-term reference the viewer acknowledged (a keyframe when the encoder
  /// has none).
  case recovery
}

public protocol VideoEncoder: AnyObject, Sendable {
  var settings: EncoderSettings { get }
  func encode(_ frame: VideoFrame, request: EncodeRequest)
  /// The viewer decoded the frame carrying this long-term reference token.
  func acknowledge(ltrToken: UInt32)
  func setBitrate(_ bitrate: Int)
  func invalidate()
}

public protocol VideoDecoder: AnyObject, Sendable {
  /// Decodes in order; frames that can't be decoded (a lost reference) report `onNeedsKeyframe`.
  func decode(_ frame: EncodedFrame)
  func invalidate()
}

public protocol InputInjector: AnyObject, Sendable {
  func inject(_ event: InputEvent, into geometry: CaptureGeometry)
}
