#if os(macOS)
import CoreGraphics
import Foundation
import RemoteMacPrivate

/// A display only Remote sees: a private CGVirtualDisplay (Ideas/Remote Capture.md). A shared window moves onto it,
/// so it stays "visible" and keeps rendering while minimized from the user's point of view, and its menus and
/// popovers come along in the capture. It disappears when this object is released.
///
/// One at a time: ScreenCaptureKit captures the last connected virtual display whatever the filter says (FB17797423).
public final class VirtualDisplay: @unchecked Sendable {
  public let displayID: CGDirectDisplayID
  private let display: CGVirtualDisplay
  public let pointSize: CGSize

  /// `pointSize` in points; the display is HiDPI, so it has twice as many pixels each way.
  public init(name: String = "Remote", pointSize: CGSize, refreshRate: Double = 60) throws {
    guard RMPVirtualDisplaysAvailable() else { throw VirtualDisplayError.unavailable }
    let width = UInt32(pointSize.width)
    let height = UInt32(pointSize.height)
    let descriptor = CGVirtualDisplayDescriptor()
    descriptor.queue = DispatchQueue(label: "dev.v57.remote.virtual-display")
    descriptor.name = name
    descriptor.maxPixelsWide = width * 2
    descriptor.maxPixelsHigh = height * 2
    // About 220 pixels per inch, like a Retina panel.
    descriptor.sizeInMillimeters = CGSize(width: Double(width * 2) / 220 * 25.4, height: Double(height * 2) / 220 * 25.4)
    // macOS 14+ wants a nonzero vendor and a serial unique among virtual displays (Chromium's notes). The serial
    // stays the same on this Mac: macOS writes a colour profile per new display (/Library/ColorSync/Profiles/Displays)
    // and remembers its arrangement, so a fresh serial each time would leave a profile behind per share.
    descriptor.vendorID = 0x7657
    descriptor.productID = 0x0001
    descriptor.serialNum = Self.serialNumber
    guard let display = CGVirtualDisplay(descriptor: descriptor) else { throw VirtualDisplayError.creationFailed }
    let settings = CGVirtualDisplaySettings()
    settings.hiDPI = 1
    settings.modes = [CGVirtualDisplayMode(width: width, height: height, refreshRate: refreshRate)]
    guard display.apply(settings) else { throw VirtualDisplayError.creationFailed }
    self.display = display
    self.displayID = display.displayID
    self.pointSize = pointSize
  }

  static var serialNumber: UInt32 {
    let key = "RemoteVirtualDisplaySerial"
    if let stored = UserDefaults.standard.object(forKey: key) as? Int, stored > 0 { return UInt32(stored) }
    let serial = UInt32.random(in: 1...UInt32(Int32.max))
    UserDefaults.standard.set(Int(serial), forKey: key)
    return serial
  }

  /// Where the display sits in global coordinates (points, top-left origin).
  public var bounds: CGRect { CGDisplayBounds(displayID) }

  /// Waits until macOS has the display in its arrangement.
  public func waitUntilOnline(timeout: TimeInterval = 3) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if CGDisplayIsOnline(displayID) != 0, bounds.width > 0 { return true }
      try? await Task.sleep(for: .milliseconds(50))
    }
    return false
  }
}

public enum VirtualDisplayError: Error {
  case unavailable
  case creationFailed
  case notOnline
}
#endif
