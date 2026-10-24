import Foundation

// The layer boundaries. Every implementation (ScreenCaptureKit or a test pattern, VideoToolbox or a pass-through,
// QUIC or a loopback) sits behind one of these, so a session can be assembled from any combination.

/// A captured or decoded picture. `image` is the platform's surface: a `CVPixelBuffer` on Apple platforms.
public struct VideoFrame: @unchecked Sendable {
  public let image: AnyObject
  public let width: Int
  public let height: Int
  /// Host monotonic time in microseconds when the frame was captured.
  public let time: UInt64

  public init(image: AnyObject, width: Int, height: Int, time: UInt64) {
    self.image = image
    self.width = width
    self.height = height
    self.time = time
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

  public init(
    x: Double, y: Double, width: Double, height: Double, displayID: UInt32, processID: Int32? = nil,
    windowID: UInt32? = nil
  ) {
    self.x = x
    self.y = y
    self.width = width
    self.height = height
    self.displayID = displayID
    self.processID = processID
    self.windowID = windowID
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

  public init(fps: Int = 60, maxDimension: Int = 2560) {
    self.fps = fps
    self.maxDimension = maxDimension
  }
}

public protocol CaptureSource: AnyObject, Sendable {
  var name: String { get }
  /// Starts delivering frames on a background queue. Frames arrive only when the content changes.
  func start(_ settings: CaptureSettings, onFrame: @escaping @Sendable (VideoFrame) -> Void) async throws
  func stop() async
  /// The most recent frame, re-encoded when the viewer asks for a keyframe while nothing changes.
  var lastFrame: VideoFrame? { get }
  var geometry: CaptureGeometry? { get }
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
