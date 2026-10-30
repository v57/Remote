import Foundation
import RemoteCore

/// A picture in memory: BGRA, 8 bits per channel, rows packed. Everything the agent tools draw or compare is one.
public struct Bitmap: Sendable, Equatable {
  public let width: Int
  public let height: Int
  public var pixels: [UInt8]

  public init(width: Int, height: Int, fill: Color = .black) {
    self.width = max(width, 0)
    self.height = max(height, 0)
    pixels = [UInt8](repeating: 0, count: self.width * self.height * 4)
    if fill.a == 255 {
      pixels.withUnsafeMutableBytes { Self.repeatPixel(fill, at: $0.baseAddress!, count: self.width * self.height) }
    } else {
      self.fill(Rect(x: 0, y: 0, width: width, height: height), fill)
    }
  }

  /// Writes `count` pixels of `c` from `start` by doubling copies, so it's quick without optimization too.
  static func repeatPixel(_ c: Color, at start: UnsafeMutableRawPointer, count: Int) {
    guard count > 0 else { return }
    let p = start.assumingMemoryBound(to: UInt8.self)
    p[0] = c.b
    p[1] = c.g
    p[2] = c.r
    p[3] = c.a
    var done = 1
    while done < count {
      let n = min(done, count - done)
      (start + done * 4).copyMemory(from: start, byteCount: n * 4)
      done += n
    }
  }

  public init(width: Int, height: Int, pixels: [UInt8]) {
    precondition(pixels.count == width * height * 4)
    self.width = width
    self.height = height
    self.pixels = pixels
  }

  /// A copy of `frame` (or the part `rect` of it, in its pixels).
  public init(_ frame: PixelFrame, rect: Rect? = nil) {
    let r = (rect ?? Rect(x: 0, y: 0, width: frame.width, height: frame.height)).clamped(
      width: frame.width, height: frame.height)
    width = r.width
    height = r.height
    pixels = [UInt8](repeating: 0, count: r.width * r.height * 4)
    let w = r.width
    pixels.withUnsafeMutableBytes { out in
      for row in 0..<r.height {
        let source = frame.base + (r.y + row) * frame.bytesPerRow + r.x * 4
        (out.baseAddress! + row * w * 4).copyMemory(from: source, byteCount: w * 4)
      }
    }
    // Captures can leave alpha at 0; pictures here are opaque.
    if pixels.count >= 4, pixels[3] != 255 { for i in stride(from: 3, to: pixels.count, by: 4) { pixels[i] = 255 } }
  }

  public var size: Size { Size(width: width, height: height) }
  public var bounds: Rect { Rect(x: 0, y: 0, width: width, height: height) }

  @inline(__always) public func index(_ x: Int, _ y: Int) -> Int { (y * width + x) * 4 }

  public func color(_ x: Int, _ y: Int) -> Color {
    let i = index(x, y)
    return Color(r: pixels[i + 2], g: pixels[i + 1], b: pixels[i], a: pixels[i + 3])
  }

  public mutating func set(_ x: Int, _ y: Int, _ c: Color) {
    guard x >= 0, y >= 0, x < width, y < height else { return }
    let i = index(x, y)
    if c.a == 255 {
      pixels[i] = c.b
      pixels[i + 1] = c.g
      pixels[i + 2] = c.r
    } else {
      let a = Int(c.a)
      pixels[i] = UInt8((Int(c.b) * a + Int(pixels[i]) * (255 - a)) / 255)
      pixels[i + 1] = UInt8((Int(c.g) * a + Int(pixels[i + 1]) * (255 - a)) / 255)
      pixels[i + 2] = UInt8((Int(c.r) * a + Int(pixels[i + 2]) * (255 - a)) / 255)
    }
    pixels[i + 3] = 255
  }

  public mutating func fill(_ rect: Rect, _ c: Color) {
    let r = rect.clamped(width: width, height: height)
    guard r.width > 0, r.height > 0 else { return }
    if c.a == 255 {
      // One row, then copies of it.
      let w = width
      pixels.withUnsafeMutableBytes { raw in
        let first = raw.baseAddress! + (r.y * w + r.x) * 4
        Self.repeatPixel(c, at: first, count: r.width)
        for y in (r.y + 1)..<max(r.maxY, r.y + 1) {
          (raw.baseAddress! + (y * w + r.x) * 4).copyMemory(from: first, byteCount: r.width * 4)
        }
      }
    } else {
      for y in r.y..<r.maxY { for x in r.x..<r.maxX { set(x, y, c) } }
    }
  }

  /// A rectangle's outline, `thickness` pixels inside it.
  public mutating func stroke(_ rect: Rect, _ c: Color, thickness: Int = 1) {
    let t = max(1, thickness)
    fill(Rect(x: rect.x, y: rect.y, width: rect.width, height: t), c)
    fill(Rect(x: rect.x, y: rect.maxY - t, width: rect.width, height: t), c)
    fill(Rect(x: rect.x, y: rect.y, width: t, height: rect.height), c)
    fill(Rect(x: rect.maxX - t, y: rect.y, width: t, height: rect.height), c)
  }

  public mutating func line(from a: (x: Int, y: Int), to b: (x: Int, y: Int), _ c: Color, thickness: Int = 1) {
    let dx = abs(b.x - a.x)
    let dy = -abs(b.y - a.y)
    let sx = a.x < b.x ? 1 : -1
    let sy = a.y < b.y ? 1 : -1
    var err = dx + dy
    var (x, y) = a
    let half = (thickness - 1) / 2
    while true {
      if thickness <= 1 { set(x, y, c) } else { fill(Rect(x: x - half, y: y - half, width: thickness, height: thickness), c) }
      if x == b.x && y == b.y { break }
      let e2 = 2 * err
      if e2 >= dy {
        err += dy
        x += sx
      }
      if e2 <= dx {
        err += dx
        y += sy
      }
    }
  }

  /// Copies `other` with its top-left corner at (x, y), clipped.
  public mutating func draw(_ other: Bitmap, at x: Int, _ y: Int) {
    let target = Rect(x: x, y: y, width: other.width, height: other.height).clamped(width: width, height: height)
    guard target.width > 0, target.height > 0 else { return }
    let sx = target.x - x
    let sy = target.y - y
    let w = target.width
    let ownWidth = width
    pixels.withUnsafeMutableBytes { out in
      other.pixels.withUnsafeBytes { src in
        for row in 0..<target.height {
          (out.baseAddress! + ((target.y + row) * ownWidth + target.x) * 4).copyMemory(
            from: src.baseAddress! + other.index(sx, sy + row), byteCount: w * 4)
        }
      }
    }
  }

  public func cropped(_ rect: Rect) -> Bitmap {
    let r = rect.clamped(width: width, height: height)
    var out = Bitmap(width: r.width, height: r.height)
    out.pixels.withUnsafeMutableBytes { dst in
      pixels.withUnsafeBytes { src in
        for row in 0..<r.height {
          (dst.baseAddress! + row * r.width * 4).copyMemory(
            from: src.baseAddress! + index(r.x, r.y + row), byteCount: r.width * 4)
        }
      }
    }
    return out
  }

  /// Scaled to `w`×`h`: nearest pixel when enlarging (pixels stay pixels), the average of the covered pixels when
  /// shrinking (text stays legible).
  public func scaled(width w: Int, height h: Int) -> Bitmap {
    let w = max(w, 1)
    let h = max(h, 1)
    if w == width && h == height { return self }
    var out = Bitmap(width: w, height: h)
    let fx = Double(width) / Double(w)
    let fy = Double(height) / Double(h)
    pixels.withUnsafeBufferPointer { src in
      out.pixels.withUnsafeMutableBufferPointer { dst in
        for y in 0..<h {
          let y0 = Int(Double(y) * fy)
          let y1 = max(y0 + 1, min(height, Int(Double(y + 1) * fy)))
          for x in 0..<w {
            let x0 = Int(Double(x) * fx)
            let x1 = max(x0 + 1, min(width, Int(Double(x + 1) * fx)))
            var b = 0, g = 0, r = 0
            for yy in y0..<y1 {
              var i = (yy * width + x0) * 4
              for _ in x0..<x1 {
                b += Int(src[i])
                g += Int(src[i + 1])
                r += Int(src[i + 2])
                i += 4
              }
            }
            let n = (y1 - y0) * (x1 - x0)
            let o = (y * w + x) * 4
            dst[o] = UInt8(b / n)
            dst[o + 1] = UInt8(g / n)
            dst[o + 2] = UInt8(r / n)
            dst[o + 3] = 255
          }
        }
      }
    }
    return out
  }

  public func scaled(by factor: Double) -> Bitmap {
    scaled(width: Int((Double(width) * factor).rounded()), height: Int((Double(height) * factor).rounded()))
  }

  /// Every pixel at `amount` (0...1) of the way towards `c`.
  public mutating func tint(_ c: Color, amount: Double) {
    let a = Int(amount * 256)
    for i in stride(from: 0, to: pixels.count, by: 4) {
      pixels[i] = UInt8((Int(pixels[i]) * (256 - a) + Int(c.b) * a) >> 8)
      pixels[i + 1] = UInt8((Int(pixels[i + 1]) * (256 - a) + Int(c.g) * a) >> 8)
      pixels[i + 2] = UInt8((Int(pixels[i + 2]) * (256 - a) + Int(c.r) * a) >> 8)
    }
  }
}

public struct Color: Sendable, Equatable, Hashable {
  public var r: UInt8
  public var g: UInt8
  public var b: UInt8
  public var a: UInt8
  public init(r: UInt8, g: UInt8, b: UInt8, a: UInt8 = 255) {
    self.r = r
    self.g = g
    self.b = b
    self.a = a
  }
  public init(hex: UInt32, alpha: UInt8 = 255) {
    self.init(r: UInt8(hex >> 16 & 0xFF), g: UInt8(hex >> 8 & 0xFF), b: UInt8(hex & 0xFF), a: alpha)
  }
  public func with(alpha: UInt8) -> Color { Color(r: r, g: g, b: b, a: alpha) }
  public var hex: String { String(format: "#%02X%02X%02X", r, g, b) }

  public static let black = Color(r: 0, g: 0, b: 0)
  public static let white = Color(r: 255, g: 255, b: 255)
  /// The sheets' own colours: a dark page so screenshots of light and dark apps both stand out.
  public static let page = Color(hex: 0x1C1C1E)
  public static let panel = Color(hex: 0x2C2C2E)
  public static let label = Color(hex: 0xE5E5EA)
  public static let dim = Color(hex: 0x8E8E93)
  public static let accent = Color(hex: 0xFF375F)
  public static let marker = Color(hex: 0xFFD60A)
  public static let changed = Color(hex: 0xFF2DAA)
  public static let added = Color(hex: 0x30D158)
}

/// Integer pixel rectangle, top-left origin.
public struct Rect: Sendable, Equatable, Hashable, Codable {
  public var x: Int
  public var y: Int
  public var width: Int
  public var height: Int
  public init(x: Int, y: Int, width: Int, height: Int) {
    self.x = x
    self.y = y
    self.width = width
    self.height = height
  }
  public var maxX: Int { x + width }
  public var maxY: Int { y + height }
  public var isEmpty: Bool { width <= 0 || height <= 0 }
  public var area: Int { max(width, 0) * max(height, 0) }

  public func clamped(width w: Int, height h: Int) -> Rect {
    let x0 = min(max(x, 0), w)
    let y0 = min(max(y, 0), h)
    let x1 = min(max(maxX, x0), w)
    let y1 = min(max(maxY, y0), h)
    return Rect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
  }
  public func union(_ o: Rect) -> Rect {
    if isEmpty { return o }
    if o.isEmpty { return self }
    let x0 = min(x, o.x)
    let y0 = min(y, o.y)
    return Rect(x: x0, y: y0, width: max(maxX, o.maxX) - x0, height: max(maxY, o.maxY) - y0)
  }
  public func intersection(_ o: Rect) -> Rect {
    let x0 = max(x, o.x)
    let y0 = max(y, o.y)
    let x1 = min(maxX, o.maxX)
    let y1 = min(maxY, o.maxY)
    return x1 > x0 && y1 > y0 ? Rect(x: x0, y: y0, width: x1 - x0, height: y1 - y0) : Rect(x: 0, y: 0, width: 0, height: 0)
  }
  public func insetBy(_ d: Int) -> Rect { Rect(x: x + d, y: y + d, width: width - 2 * d, height: height - 2 * d) }
  public func contains(_ px: Int, _ py: Int) -> Bool { px >= x && py >= y && px < maxX && py < maxY }
}

public struct Size: Sendable, Equatable, Hashable {
  public var width: Int
  public var height: Int
  public init(width: Int, height: Int) {
    self.width = width
    self.height = height
  }
}
