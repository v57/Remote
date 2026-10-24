import Foundation
import RemoteFECKernel

/// Systematic Reed-Solomon erasure coding over GF(2⁸) with a Cauchy matrix (Ideas/Remote Transport.md, as Moonlight
/// does it): `k` data shards and `m` parity shards of one size; any `k` of the `k + m` rebuild the data.
public enum ReedSolomon {
  /// At most this many shards (data + parity) per block.
  public static let maxShards = 256

  /// Parity shards for equally sized `data` shards.
  public static func parity(for data: [[UInt8]], count m: Int) -> [[UInt8]] {
    let k = data.count
    precondition(k > 0 && m >= 0 && k + m <= maxShards)
    let size = data[0].count
    var out = [[UInt8]](repeating: [UInt8](repeating: 0, count: size), count: m)
    for j in 0..<m {
      out[j].withUnsafeMutableBufferPointer { dst in
        for i in 0..<k {
          data[i].withUnsafeBufferPointer { src in GF.mulAdd(dst, src, cauchy(row: j, column: i, k: k)) }
        }
      }
    }
    return out
  }

  /// Rebuilds the `k` data shards from any `k` shards: `shards[i]` is shard `i` (data first, then parity) or nil.
  /// Returns nil when fewer than `k` are present.
  public static func reconstruct(_ shards: [[UInt8]?], dataCount k: Int) -> [[UInt8]]? {
    let present = shards.indices.filter { shards[$0] != nil }
    guard present.count >= k else { return nil }
    if (0..<k).allSatisfy({ shards[$0] != nil }) { return (0..<k).map { shards[$0]! } }
    let rows = Array(present.prefix(k))
    let size = shards[rows[0]]!.count
    // The rows of the encoding matrix ([I; C]) for the shards we have, inverted, map them back to the data.
    var matrix = [UInt8](repeating: 0, count: k * k)
    for (r, shard) in rows.enumerated() {
      for c in 0..<k {
        matrix[r * k + c] = shard < k ? (shard == c ? 1 : 0) : cauchy(row: shard - k, column: c, k: k)
      }
    }
    guard let inverse = GF.invert(matrix, size: k) else { return nil }
    var data = [[UInt8]](repeating: [], count: k)
    for i in 0..<k {
      if let shard = shards[i] { data[i] = shard; continue }
      var out = [UInt8](repeating: 0, count: size)
      out.withUnsafeMutableBufferPointer { dst in
        for (r, shard) in rows.enumerated() {
          shards[shard]!.withUnsafeBufferPointer { src in GF.mulAdd(dst, src, inverse[i * k + r]) }
        }
      }
      data[i] = out
    }
    return data
  }

  /// 1 / (x_j + y_i) with x_j = k + j and y_i = i: every square submatrix of [I; C] is invertible.
  static func cauchy(row j: Int, column i: Int, k: Int) -> UInt8 {
    GF.inverse(UInt8(truncatingIfNeeded: k + j) ^ UInt8(truncatingIfNeeded: i))
  }
}

/// Arithmetic in GF(2⁸) with the polynomial x⁸ + x⁴ + x³ + x² + 1 (0x11D).
enum GF {
  static let exp: [UInt8] = {
    var table = [UInt8](repeating: 0, count: 512)
    var x = 1
    for i in 0..<255 {
      table[i] = UInt8(x)
      x <<= 1
      if x & 0x100 != 0 { x ^= 0x11D }
    }
    for i in 255..<512 { table[i] = table[i - 255] }
    return table
  }()

  static let log: [Int] = {
    var table = [Int](repeating: 0, count: 256)
    for i in 0..<255 { table[Int(exp[i])] = i }
    return table
  }()

  /// mul[a * 256 + b] = a·b, so a row operation is one lookup per byte.
  static let mul: [UInt8] = {
    var table = [UInt8](repeating: 0, count: 65_536)
    for a in 1..<256 {
      for b in 1..<256 { table[a << 8 | b] = exp[log[a] + log[b]] }
    }
    return table
  }()

  static func multiply(_ a: UInt8, _ b: UInt8) -> UInt8 { mul[Int(a) << 8 | Int(b)] }

  static func inverse(_ a: UInt8) -> UInt8 {
    precondition(a != 0)
    return exp[255 - log[Int(a)]]
  }

  /// dst ^= c · src, byte by byte.
  static func mulAdd(_ dst: UnsafeMutableBufferPointer<UInt8>, _ src: UnsafeBufferPointer<UInt8>, _ c: UInt8) {
    guard c != 0 else { return }
    let n = min(dst.count, src.count)
    guard n > 0 else { return }
    if c == 1 { return rmp_xor(dst.baseAddress!, src.baseAddress!, n) }
    mul.withUnsafeBufferPointer { table in rmp_gf_mul_add(dst.baseAddress!, src.baseAddress!, table.baseAddress! + Int(c) << 8, n) }
  }

  /// Gauss-Jordan inversion of a `size`×`size` matrix (row-major); nil when singular.
  static func invert(_ input: [UInt8], size n: Int) -> [UInt8]? {
    var a = input
    var inv = [UInt8](repeating: 0, count: n * n)
    for i in 0..<n { inv[i * n + i] = 1 }
    for col in 0..<n {
      guard let pivot = (col..<n).first(where: { a[$0 * n + col] != 0 }) else { return nil }
      if pivot != col {
        for c in 0..<n {
          a.swapAt(pivot * n + c, col * n + c)
          inv.swapAt(pivot * n + c, col * n + c)
        }
      }
      let scale = inverse(a[col * n + col])
      for c in 0..<n {
        a[col * n + c] = multiply(a[col * n + c], scale)
        inv[col * n + c] = multiply(inv[col * n + c], scale)
      }
      for r in 0..<n where r != col {
        let factor = a[r * n + col]
        guard factor != 0 else { continue }
        for c in 0..<n {
          a[r * n + c] ^= multiply(factor, a[col * n + c])
          inv[r * n + c] ^= multiply(factor, inv[col * n + c])
        }
      }
    }
    return inv
  }
}
