#if os(macOS)
import CoreGraphics
import CoreVideo
import Foundation

/// A hash of a picture that leaves out one part of it: macOS's window-sharing indicator, the pill the system draws in
/// a shared window's title bar, animates for as long as the sharing goes on, so ScreenCaptureKit keeps delivering
/// frames (the whole frame dirty) of a window that otherwise stands still, and waits for a still picture never ended.
/// Hashes 8 bytes at every 16th byte of every 8th row of the first plane (luma for 4:2:0, pixels for BGRA): a glyph
/// typed at 2x still shows. Reading a frame back from its surface costs a few milliseconds, so this runs on demand,
/// not for every frame.
enum PictureFingerprint {
  private static let rowStep = 8
  private static let byteStep = 16

  static func of(_ image: CVPixelBuffer, excluding excluded: CGRect?) -> UInt64 {
    CVPixelBufferLockBaseAddress(image, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
    let planar = CVPixelBufferIsPlanar(image)
    guard let base = planar ? CVPixelBufferGetBaseAddressOfPlane(image, 0) : CVPixelBufferGetBaseAddress(image) else {
      return 0
    }
    return of(
      base: UnsafeRawPointer(base),
      width: planar ? CVPixelBufferGetWidthOfPlane(image, 0) : CVPixelBufferGetWidth(image),
      height: planar ? CVPixelBufferGetHeightOfPlane(image, 0) : CVPixelBufferGetHeight(image),
      bytesPerRow: planar ? CVPixelBufferGetBytesPerRowOfPlane(image, 0) : CVPixelBufferGetBytesPerRow(image),
      bytesPerPixel: planar ? 1 : 4, excluding: excluded)
  }

  /// `excluded` is in the picture's pixels.
  static func of(
    base: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int, bytesPerPixel: Int, excluding excluded: CGRect?
  ) -> UInt64 {
    let skipX0 = excluded.map { Int($0.minX) * bytesPerPixel } ?? 0, skipX1 = excluded.map { Int($0.maxX) * bytesPerPixel } ?? 0
    let skipY0 = excluded.map { Int($0.minY) } ?? 0, skipY1 = excluded.map { Int($0.maxY) } ?? 0
    // Read through a typed pointer: its subscript is inlined even without optimization, where
    // `load(fromByteOffset:as:)` is a generic call.
    let bytes = base.assumingMemoryBound(to: UInt8.self)
    let lastByte = width * bytesPerPixel - 8
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    var y = 0
    while y < height {
      let row = bytes + y &* bytesPerRow
      let skipsRow = y >= skipY0 && y < skipY1
      var x = 0
      while x <= lastByte {
        if !(skipsRow && x >= skipX0 && x < skipX1) {
          let p = row + x
          let value =
            UInt64(p[0]) | UInt64(p[1]) << 8 | UInt64(p[2]) << 16 | UInt64(p[3]) << 24 | UInt64(p[4]) << 32
            | UInt64(p[5]) << 40 | UInt64(p[6]) << 48 | UInt64(p[7]) << 56
          hash = (hash ^ value) &* 0x100_0000_01b3
        }
        x &+= byteStep
      }
      y &+= rowStep
    }
    return hash
  }
}
#endif
