import Foundation

#if canImport(ImageIO)
import CoreGraphics
import ImageIO
#endif

/// PNG files for the agent tools. Encoding works everywhere (a small deflate written here, used where ImageIO isn't);
/// decoding needs ImageIO, so it's for the viewer side on Apple platforms.
public enum PNG {
  public static func encode(_ bitmap: Bitmap) -> Data {
    #if canImport(ImageIO)
    if let data = encodeWithImageIO(bitmap) { return data }
    #endif
    return encodePortable(bitmap)
  }

  /// The portable encoder: per-row adaptive filters, then deflate with fixed Huffman codes and LZ77 matches.
  public static func encodePortable(_ bitmap: Bitmap) -> Data {
    var png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    var header = Data()
    header.appendBig(UInt32(bitmap.width))
    header.appendBig(UInt32(bitmap.height))
    header.append(contentsOf: [8, 6, 0, 0, 0])  // 8 bits, RGBA, deflate, adaptive filtering, no interlace
    png.chunk("IHDR", header)
    png.chunk("IDAT", zlib(filtered(bitmap)))
    png.chunk("IEND", Data())
    return png
  }

  /// Rows as RGBA, each behind the filter that leaves the smallest sum of absolute differences.
  static func filtered(_ bitmap: Bitmap) -> [UInt8] {
    let stride = bitmap.width * 4
    var out = [UInt8]()
    out.reserveCapacity((stride + 1) * bitmap.height)
    var previous = [UInt8](repeating: 0, count: stride)
    var row = [UInt8](repeating: 0, count: stride)
    var candidate = [UInt8](repeating: 0, count: stride)
    var best = [UInt8](repeating: 0, count: stride)
    bitmap.pixels.withUnsafeBufferPointer { p in
      for y in 0..<bitmap.height {
        let base = y * stride
        for x in 0..<bitmap.width {
          let i = base + x * 4
          row[x * 4] = p[i + 2]
          row[x * 4 + 1] = p[i + 1]
          row[x * 4 + 2] = p[i]
          row[x * 4 + 3] = p[i + 3]
        }
        var bestType: UInt8 = 0
        var bestScore = Int.max
        for type in UInt8(0)...4 {
          var score = 0
          for i in 0..<stride {
            let a = i >= 4 ? Int(row[i - 4]) : 0
            let b = Int(previous[i])
            let c = i >= 4 ? Int(previous[i - 4]) : 0
            let predictor: Int
            switch type {
            case 0: predictor = 0
            case 1: predictor = a
            case 2: predictor = b
            case 3: predictor = (a + b) / 2
            default:
              let pa = abs(b - c)
              let pb = abs(a - c)
              let pc = abs(a + b - 2 * c)
              predictor = pa <= pb && pa <= pc ? a : pb <= pc ? b : c
            }
            let v = UInt8(truncatingIfNeeded: Int(row[i]) - predictor)
            candidate[i] = v
            score += v < 128 ? Int(v) : 256 - Int(v)
          }
          if score < bestScore {
            bestScore = score
            bestType = type
            swap(&best, &candidate)
          }
        }
        out.append(bestType)
        out.append(contentsOf: best)
        swap(&previous, &row)
      }
    }
    return out
  }

  // MARK: Deflate

  static func zlib(_ input: [UInt8]) -> Data {
    var bits = BitWriter()
    bits.data.append(contentsOf: [0x78, 0x01])
    bits.write(1, count: 1)  // final block
    bits.write(1, count: 2)  // fixed Huffman codes
    let n = input.count
    let windowSize = 32_768
    var head = [Int32](repeating: -1, count: 1 << 15)
    var chain = [Int32](repeating: -1, count: windowSize)
    input.withUnsafeBufferPointer { p in
      @inline(__always) func hash(_ i: Int) -> Int {
        (Int(p[i]) << 10 ^ Int(p[i + 1]) << 5 ^ Int(p[i + 2])) & 0x7FFF
      }
      func insert(_ i: Int) {
        guard i + 2 < n else { return }
        let h = hash(i)
        chain[i & (windowSize - 1)] = head[h]
        head[h] = Int32(i)
      }
      var i = 0
      while i < n {
        var bestLength = 0
        var bestDistance = 0
        if i + 2 < n {
          var candidate = Int(head[hash(i)])
          var tries = 32
          let limit = min(258, n - i)
          while candidate >= 0, i - candidate <= windowSize, tries > 0 {
            if p[candidate + bestLength] == p[i + bestLength] || bestLength == 0 {
              var length = 0
              while length < limit, p[candidate + length] == p[i + length] { length += 1 }
              if length > bestLength {
                bestLength = length
                bestDistance = i - candidate
                if length == limit { break }
              }
            }
            let next = Int(chain[candidate & (windowSize - 1)])
            if next >= candidate { break }
            candidate = next
            tries -= 1
          }
        }
        if bestLength >= 3 {
          bits.length(bestLength)
          bits.distance(bestDistance)
          for k in 0..<bestLength { insert(i + k) }
          i += bestLength
        } else {
          bits.literal(Int(p[i]))
          insert(i)
          i += 1
        }
      }
    }
    bits.literal(256)
    bits.flush()
    var adler = Adler32()
    adler.update(input)
    bits.data.appendBig(adler.value)
    return bits.data
  }

  struct BitWriter {
    var data = Data()
    var buffer: UInt32 = 0
    var count: UInt32 = 0

    mutating func write(_ value: Int, count n: Int) {
      buffer |= UInt32(value) << count
      count += UInt32(n)
      while count >= 8 {
        data.append(UInt8(buffer & 0xFF))
        buffer >>= 8
        count -= 8
      }
    }

    /// A Huffman code, most significant bit first.
    mutating func code(_ code: Int, length: Int) {
      var reversed = 0
      for b in 0..<length where code & (1 << b) != 0 { reversed |= 1 << (length - 1 - b) }
      write(reversed, count: length)
    }

    mutating func literal(_ v: Int) {
      switch v {
      case 0...143: code(0x30 + v, length: 8)
      case 144...255: code(0x190 + v - 144, length: 9)
      case 256...279: code(v - 256, length: 7)
      default: code(0xC0 + v - 280, length: 8)
      }
    }

    static let lengthBase = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258]
    static let lengthExtra = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0]
    static let distanceBase = [
      1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145,
      8193, 12289, 16385, 24577,
    ]
    static let distanceExtra = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13]

    mutating func length(_ length: Int) {
      var s = Self.lengthBase.count - 1
      while Self.lengthBase[s] > length { s -= 1 }
      literal(257 + s)
      if Self.lengthExtra[s] > 0 { write(length - Self.lengthBase[s], count: Self.lengthExtra[s]) }
    }

    mutating func distance(_ distance: Int) {
      var s = Self.distanceBase.count - 1
      while Self.distanceBase[s] > distance { s -= 1 }
      code(s, length: 5)
      if Self.distanceExtra[s] > 0 { write(distance - Self.distanceBase[s], count: Self.distanceExtra[s]) }
    }

    mutating func flush() {
      if count > 0 { data.append(UInt8(buffer & 0xFF)) }
      buffer = 0
      count = 0
    }
  }

  struct Adler32 {
    var a: UInt32 = 1
    var b: UInt32 = 0
    mutating func update(_ bytes: [UInt8]) {
      var i = 0
      while i < bytes.count {
        let end = min(i + 5552, bytes.count)
        while i < end {
          a += UInt32(bytes[i])
          b += a
          i += 1
        }
        a %= 65521
        b %= 65521
      }
    }
    var value: UInt32 { b << 16 | a }
  }

  static let crcTable: [UInt32] = (0..<256).map { n -> UInt32 in
    var c = UInt32(n)
    for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
    return c
  }

  static func crc32(_ data: Data) -> UInt32 {
    var c: UInt32 = 0xFFFF_FFFF
    for byte in data { c = crcTable[Int((c ^ UInt32(byte)) & 0xFF)] ^ (c >> 8) }
    return c ^ 0xFFFF_FFFF
  }

  // MARK: ImageIO

  #if canImport(ImageIO)
  static func cgImage(_ bitmap: Bitmap) -> CGImage? {
    let data = Data(bitmap.pixels) as CFData
    guard let provider = CGDataProvider(data: data) else { return nil }
    return CGImage(
      width: bitmap.width, height: bitmap.height, bitsPerComponent: 8, bitsPerPixel: 32,
      bytesPerRow: bitmap.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
  }

  static func encodeWithImageIO(_ bitmap: Bitmap) -> Data? {
    guard bitmap.width > 0, bitmap.height > 0, let image = cgImage(bitmap) else { return nil }
    let out = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(out as CFMutableData, "public.png" as CFString, 1, nil)
    else { return nil }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { return nil }
    return out as Data
  }

  /// Any image file ImageIO reads, as a bitmap in sRGB.
  public static func decode(_ data: Data) -> Bitmap? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
      let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
    else { return nil }
    return bitmap(image)
  }

  public static func bitmap(_ image: CGImage) -> Bitmap? {
    var bitmap = Bitmap(width: image.width, height: image.height)
    let drawn = bitmap.pixels.withUnsafeMutableBytes { p -> Bool in
      guard
        let context = CGContext(
          data: p.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
          bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
      else { return false }
      context.setFillColor(CGColor(gray: 1, alpha: 1))
      context.fill(CGRect(x: 0, y: 0, width: image.width, height: image.height))
      context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
      return true
    }
    return drawn ? bitmap : nil
  }
  #endif
}

extension Data {
  mutating func appendBig(_ v: UInt32) {
    append(contentsOf: [UInt8(v >> 24), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)])
  }

  mutating func chunk(_ type: String, _ body: Data) {
    appendBig(UInt32(body.count))
    var typed = Data(type.utf8)
    typed.append(body)
    append(typed)
    appendBig(PNG.crc32(typed))
  }
}
