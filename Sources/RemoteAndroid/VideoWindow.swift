#if os(Android)
import CRemoteAndroid
import Foundation
import RemoteCore

/// The native window a session's decoder draws into. The video view hands it over and takes it back as it comes and goes;
/// the decoder follows.
public final class VideoWindow: @unchecked Sendable {
  private let lock = NSLock()
  private var window: UnsafeMutableRawPointer?
  private weak var decoder: MediaCodecDecoder?

  public init() {}

  deinit { if let window { ra_window_release(window) } }

  /// The `ANativeWindow` to draw into (main thread); nil when it goes away: nothing draws into it once this returns.
  public func set(_ new: UnsafeMutableRawPointer?) {
    if let new { ra_window_retain(new) }
    let (old, decoder) = lock.withLock {
      defer { window = new }
      return (window, self.decoder)
    }
    decoder?.windowChanged()
    if let old { ra_window_release(old) }
  }

  func attach(_ decoder: MediaCodecDecoder) { lock.withLock { self.decoder = decoder } }

  /// Runs `body` with the window, which stays until it returns.
  func withWindow<Result>(_ body: (UnsafeMutableRawPointer?) -> Result) -> Result {
    let window = lock.withLock { () -> UnsafeMutableRawPointer? in
      if let window { ra_window_retain(window) }
      return window
    }
    defer { if let window { ra_window_release(window) } }
    return body(window)
  }
}
#endif
