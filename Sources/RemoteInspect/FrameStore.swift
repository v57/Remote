import Foundation
import RemoteCore

/// The frames of one capture, kept as the tiles that differ from the first: an animation in a corner of a Retina
/// window costs the corner, not the window, per frame. Frames arrive while the capture runs (each one a change, as
/// sources deliver them); crops of any of them come out at the end.
public final class FrameStore: @unchecked Sendable {
  public static let tile = 32

  struct Stored {
    var time: UInt64
    /// Tile index → its pixels (rows of `tile`×4 bytes, clipped at the edges); a frame of another size keeps `full`.
    var tiles: [Int: [UInt8]]
    var full: Bitmap?
    /// The pixels that differ from the first frame (empty: none).
    var changed: Rect
  }

  public private(set) var base: Bitmap?
  private var baseTime: UInt64 = 0
  private var stored: [Stored] = []
  private let lock = NSLock()
  public let budget: Int
  public private(set) var bytes = 0
  /// Frames dropped because the budget ran out, the first at this time.
  public private(set) var overBudgetAt: UInt64?

  public init(budget: Int = 400_000_000) {
    self.budget = budget
  }

  public var count: Int { lock.withLock { stored.count + (base == nil ? 0 : 1) } }
  public var width: Int { lock.withLock { base?.width ?? 0 } }
  public var height: Int { lock.withLock { base?.height ?? 0 } }

  /// Frame times, the first frame's first.
  public var times: [UInt64] { lock.withLock { base == nil ? [] : [baseTime] + stored.map(\.time) } }

  /// Keeps `frame`; false once the budget is spent.
  @discardableResult
  public func add(_ frame: PixelFrame) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard let base else {
      self.base = Bitmap(frame)
      baseTime = frame.time
      bytes += frame.width * frame.height * 4
      return true
    }
    if bytes > budget {
      if overBudgetAt == nil { overBudgetAt = frame.time }
      return false
    }
    guard frame.width == base.width, frame.height == base.height else {
      let full = Bitmap(frame)
      bytes += full.pixels.count
      stored.append(Stored(time: frame.time, tiles: [:], full: full, changed: full.bounds))
      return true
    }
    let t = Self.tile
    let columns = (base.width + t - 1) / t
    let rows = (base.height + t - 1) / t
    var tiles: [Int: [UInt8]] = [:]
    var changed = Rect(x: 0, y: 0, width: 0, height: 0)
    base.pixels.withUnsafeBytes { basePixels in
      for ty in 0..<rows {
        for tx in 0..<columns {
          let x0 = tx * t
          let y0 = ty * t
          let w = min(t, base.width - x0)
          let h = min(t, base.height - y0)
          var differs = false
          for row in 0..<h {
            let a = frame.base + (y0 + row) * frame.bytesPerRow + x0 * 4
            let b = basePixels.baseAddress! + ((y0 + row) * base.width + x0) * 4
            if memcmp(a, b, w * 4) != 0 {
              differs = true
              break
            }
          }
          guard differs else { continue }
          var pixels = [UInt8](repeating: 0, count: w * h * 4)
          var minX = Int.max, minY = Int.max, maxX = -1, maxY = -1
          pixels.withUnsafeMutableBytes { out in
            for row in 0..<h {
              let a = frame.base + (y0 + row) * frame.bytesPerRow + x0 * 4
              (out.baseAddress! + row * w * 4).copyMemory(from: a, byteCount: w * 4)
              let b = basePixels.baseAddress! + ((y0 + row) * base.width + x0) * 4
              guard memcmp(a, b, w * 4) != 0 else { continue }
              // The row differs: its first and last differing pixels, searched from each end.
              let pa = a.assumingMemoryBound(to: UInt32.self)
              let pb = b.assumingMemoryBound(to: UInt32.self)
              var first = 0
              while first < w, pa[first] == pb[first] { first += 1 }
              var last = w - 1
              while last > first, pa[last] == pb[last] { last -= 1 }
              minX = min(minX, x0 + first)
              maxX = max(maxX, x0 + last)
              minY = min(minY, y0 + row)
              maxY = max(maxY, y0 + row)
            }
            let alpha = out.baseAddress!.assumingMemoryBound(to: UInt8.self)
            if alpha[3] != 255 { for i in stride(from: 3, to: w * h * 4, by: 4) { alpha[i] = 255 } }
          }
          tiles[ty * columns + tx] = pixels
          bytes += pixels.count
          if maxX >= 0 {
            changed = changed.union(Rect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1))
          }
        }
      }
    }
    stored.append(Stored(time: frame.time, tiles: tiles, full: nil, changed: changed))
    return true
  }

  /// Frame `index` (0: the first), or the part `rect` of it.
  public func bitmap(_ index: Int, rect: Rect? = nil) -> Bitmap {
    lock.lock()
    defer { lock.unlock() }
    guard let base else { return Bitmap(width: 1, height: 1) }
    let r = (rect ?? base.bounds)
    if index == 0 { return base.cropped(r) }
    let s = stored[index - 1]
    if let full = s.full { return full.cropped(r) }
    var out = base.cropped(r)
    let t = Self.tile
    let columns = (base.width + t - 1) / t
    let clipped = r.clamped(width: base.width, height: base.height)
    for (key, pixels) in s.tiles {
      let tx = key % columns
      let ty = key / columns
      let tileRect = Rect(x: tx * t, y: ty * t, width: min(t, base.width - tx * t), height: min(t, base.height - ty * t))
      let overlap = tileRect.intersection(clipped)
      guard !overlap.isEmpty else { continue }
      for row in 0..<overlap.height {
        let sy = overlap.y + row - tileRect.y
        let sx = overlap.x - tileRect.x
        let dy = overlap.y + row - clipped.y
        let dx = overlap.x - clipped.x
        out.pixels.withUnsafeMutableBytes { dst in
          pixels.withUnsafeBytes { src in
            (dst.baseAddress! + (dy * out.width + dx) * 4).copyMemory(
              from: src.baseAddress! + (sy * tileRect.width + sx) * 4, byteCount: overlap.width * 4)
          }
        }
      }
    }
    return out
  }

  /// The pixels of frame `index` that differ from the first frame.
  public func changed(_ index: Int) -> Rect {
    lock.withLock { index == 0 ? Rect(x: 0, y: 0, width: 0, height: 0) : stored[index - 1].changed }
  }

  /// The largest connected group of tiles that differ from the first frame in any of frames `from...through`, as
  /// pixels clipped to `rect`: the path of the thing that moved, apart from other changes (a counter elsewhere).
  public func movingPart(from: Int, through: Int, in rect: Rect) -> Rect? {
    lock.lock()
    defer { lock.unlock() }
    guard let base, through >= 1 else { return nil }
    let t = Self.tile
    let columns = (base.width + t - 1) / t
    let rows = (base.height + t - 1) / t
    var marked = Set<Int>()
    for i in max(from, 1)...min(through, stored.count) where stored[i - 1].full == nil {
      marked.formUnion(stored[i - 1].tiles.keys)
    }
    var best: (count: Int, box: Rect)?
    var seen = Set<Int>()
    for start in marked where !seen.contains(start) {
      var stack = [start]
      seen.insert(start)
      var count = 0
      var minX = Int.max, minY = Int.max, maxX = Int.min, maxY = Int.min
      while let key = stack.popLast() {
        count += 1
        let tx = key % columns
        let ty = key / columns
        minX = min(minX, tx)
        maxX = max(maxX, tx)
        minY = min(minY, ty)
        maxY = max(maxY, ty)
        for ny in max(ty - 1, 0)...min(ty + 1, rows - 1) {
          for nx in max(tx - 1, 0)...min(tx + 1, columns - 1) {
            let n = ny * columns + nx
            if marked.contains(n), !seen.contains(n) {
              seen.insert(n)
              stack.append(n)
            }
          }
        }
      }
      let box = Rect(x: minX * t, y: minY * t, width: (maxX - minX + 1) * t, height: (maxY - minY + 1) * t)
      if count > best?.count ?? 0 { best = (count, box) }
    }
    guard let box = best?.box.intersection(rect.clamped(width: base.width, height: base.height)), !box.isEmpty
    else { return nil }
    return box
  }

  /// Whether frames `a` and `b` are the same picture (in `rect`, when given).
  public func same(_ a: Int, _ b: Int, in rect: Rect? = nil) -> Bool {
    if a == b { return true }
    let ra = bitmap(a, rect: rect)
    let rb = bitmap(b, rect: rect)
    return ra == rb
  }

  /// The index of the last frame shown at `time` (the first frame when none came before).
  public func index(at time: UInt64) -> Int {
    let all = times
    var found = 0
    for (i, t) in all.enumerated() where t <= time { found = i }
    return found
  }
}
