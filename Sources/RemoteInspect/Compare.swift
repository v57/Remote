import Foundation
import RemoteCore

/// What changed between two pictures of the same screen, said exactly and shown only where it changed: a whole
/// picture that moved (a scroll) is matched first, the rest is split into regions, each read as a move, a resize, a
/// colour change or new content, and named by the element under it.
public enum Compare {
  public enum View: String, Sendable {
    /// Each changed region before, after and as a diff, under a thumbnail with the regions boxed.
    case pairs
    /// Changed pixels in magenta over a dimmed A.
    case diff
    /// A and B blended half and half.
    case onion
    /// A left of the middle, B right of it.
    case split
  }

  public struct Options: Sendable {
    /// How different two pixels may be and still count as the same: 0...1 of the largest difference in YIQ, as
    /// pixelmatch measures it (0.05 sees a one-step grey change, ignores compression wobble).
    public var tolerance = 0.05
    /// Pixels of the pictures to leave out (a clock, a spinner).
    public var ignore: [Rect] = []
    public var view = View.pairs
    public init() {}
  }

  /// One side: the picture, the elements on it (frames in points of the content) and where it sits in the content.
  public struct Side {
    public var picture: Bitmap
    public var snapshot: Snapshot?
    public var name: String
    public init(picture: Bitmap, snapshot: Snapshot?, name: String) {
      self.picture = picture
      self.snapshot = snapshot
      self.name = name
    }

    /// Pixels of the picture per point of the content.
    var scale: Double? {
      guard let s = snapshot, s.region.width > 0 else { return nil }
      return Double(picture.width) / s.region.width
    }
  }

  public struct Region: Sendable {
    /// In B's pixels.
    public var rect: Rect
    public var verdict: String
    public var element: String?
  }

  public struct Result {
    public var lines: [String]
    public var image: Bitmap
    public var regions: [Region]
    /// Whether anything changed (pixels or elements).
    public var changed: Bool
  }

  // MARK: Stills

  public static func stills(_ a: Side, _ b: Side, options: Options = Options()) -> Result {
    var a = a
    var notes: [String] = []
    // One scale: a @1x and a @2x picture of the same content.
    if a.picture.size != b.picture.size {
      let ratio = Double(b.picture.width) / Double(max(a.picture.width, 1))
      let ratioY = Double(b.picture.height) / Double(max(a.picture.height, 1))
      if abs(ratio - ratioY) < 0.01, abs(ratio - 1) > 0.01 {
        a.picture = a.picture.scaled(width: b.picture.width, height: b.picture.height)
        notes.append(String(format: "A scaled %.2fx to B's %dx%d px", ratio, b.picture.width, b.picture.height))
      }
    }
    let width = min(a.picture.width, b.picture.width)
    let height = min(a.picture.height, b.picture.height)
    if a.picture.size != b.picture.size {
      notes.append(
        "sizes differ: A \(a.picture.width)x\(a.picture.height), B \(b.picture.width)x\(b.picture.height) px; compared the top-left \(width)x\(height)")
    }
    let pa = a.picture.cropped(Rect(x: 0, y: 0, width: width, height: height))
    let pb = b.picture.cropped(Rect(x: 0, y: 0, width: width, height: height))
    let threshold = Float(35215 * options.tolerance * options.tolerance)
    let scale = b.scale ?? a.scale
    func pt(_ px: Int) -> String { scale.map { fmtPt(Double(px) / $0) + " pt" } ?? "\(px) px" }
    func size(_ w: Int, _ h: Int) -> String {
      scale.map { "\(fmtPt(Double(w) / $0))x\(fmtPt(Double(h) / $0)) pt" } ?? "\(w)x\(h) px"
    }

    // A move of everything (a scroll, content pushed down) first.
    var shift = (0, 0)
    let guess = globalShift(pa, pb)
    if guess != (0, 0) {
      let before = changedCount(pa, pb, shift: (0, 0), threshold: threshold, step: 3)
      let after = changedCount(pa, pb, shift: guess, threshold: threshold, step: 3)
      if after * 2 < before { shift = guess }
    }
    var mask = changedMask(pa, pb, shift: shift, threshold: threshold)
    for r in options.ignore {
      let c = r.clamped(width: width, height: height)
      guard !c.isEmpty else { continue }
      for y in c.y..<c.maxY { for x in c.x..<c.maxX { mask[y * width + x] = false } }
    }
    let changedPixels = mask.lazy.filter { $0 }.count
    var lines: [String] = []
    var regions: [Region] = []
    var found: [(box: Rect, verdict: Verdict)] = clusters(mask, width: width, height: height).map {
      ($0, verdict(pa, pb, box: $0, shift: shift, threshold: threshold))
    }
    // Neighbouring regions that together are one thing moving (a solid button's edges and its label): one move.
    var merging = found.count <= 40
    while merging {
      merging = false
      search: for i in found.indices {
        for j in found.indices where j > i {
          let a = found[i].box
          let b = found[j].box
          let gapX = max(0, max(a.x, b.x) - min(a.maxX, b.maxX))
          let gapY = max(0, max(a.y, b.y) - min(a.maxY, b.maxY))
          guard gapX <= 128, gapY <= 128 else { continue }
          let union = a.union(b)
          if case .moved(_, _, false) = verdict(pa, pb, box: union, shift: shift, threshold: threshold) {
            found[i] = (union, verdict(pa, pb, box: union, shift: shift, threshold: threshold))
            found.remove(at: j)
            merging = true
            break search
          }
        }
      }
    }
    // Something that left one place and appeared in another, the same picture: one move.
    var i = 0
    while i < found.count {
      if case .disappeared(let old) = found[i].verdict,
        let j = found.indices.first(where: { j in
          guard case .appeared(let new) = found[j].verdict else { return false }
          return abs(new.width - old.width) <= 2 && abs(new.height - old.height) <= 2
            && changedCount(
              pa.cropped(Rect(x: old.x - shift.0, y: old.y - shift.1, width: old.width, height: old.height)),
              pb.cropped(Rect(x: new.x, y: new.y, width: old.width, height: old.height)), shift: (0, 0),
              threshold: threshold, step: 2) * 50 < old.width * old.height / 4
        }), case .appeared(let new) = found[j].verdict
      {
        found[i] = (found[i].box.union(found[j].box), .moved(dx: new.x - old.x, dy: new.y - old.y, changed: false))
        found.remove(at: j)
        if j < i { i -= 1 }
      }
      i += 1
    }
    for (box, v) in found {
      let named = element(at: box, in: b) ?? element(at: box, in: a)
      var text = v.text(pt: pt, size: size)
      if let named, named.role.lowercased().contains("text"), case .resized = v { text = "text changed (\(text))" }
      if let named, named.role.lowercased().contains("text"), case .content = v { text = "text changed, same size" }
      regions.append(Region(rect: box, verdict: text, element: named?.name))
    }
    let elementChanges = elementDiff(a.snapshot?.elements, b.snapshot?.elements)
    let share = Double(changedPixels) / Double(max(width * height, 1)) * 100
    var head = "ok compare \(regions.count) change\(regions.count == 1 ? "" : "s")"
    head += changedPixels == 0 ? "" : String(format: share < 0.1 ? ", %.2f%% of pixels" : ", %.1f%% of pixels", share)
    if !elementChanges.isEmpty { head += ", \(elementChanges.count) element change\(elementChanges.count == 1 ? "" : "s")" }
    lines.append(head)
    lines += notes.map { "note: " + $0 }
    if shift != (0, 0) {
      var parts: [String] = []
      if shift.0 != 0 { parts.append("\(pt(abs(shift.0))) \(shift.0 > 0 ? "right" : "left")") }
      if shift.1 != 0 { parts.append("\(pt(abs(shift.1))) \(shift.1 > 0 ? "down" : "up")") }
      lines.append("everything moved " + parts.joined(separator: " and ") + " (a scroll or the content pushed); changes below are after that")
    }
    for (n, r) in regions.prefix(30).enumerated() {
      var line = "\(n + 1). \(place(r.rect, side: b, scale: scale)): \(r.verdict)"
      if let e = r.element { line += "  (\(e))" }
      lines.append(line)
    }
    if regions.count > 30 { lines.append("… \(regions.count - 30) more regions (compare a region to see them)") }
    if !elementChanges.isEmpty {
      lines.append("elements:")
      lines += elementChanges.prefix(30).map { "  " + $0 }
    }
    let image: Bitmap
    switch options.view {
    case .pairs: image = pairsImage(pa, pb, regions: regions, shift: shift, threshold: threshold, names: (a.name, b.name))
    case .diff: image = diffImage(pa, pb, mask: mask)
    case .onion: image = onionImage(pa, pb)
    case .split: image = splitImage(pa, pb)
    }
    return Result(lines: lines, image: image, regions: regions, changed: !regions.isEmpty || !elementChanges.isEmpty)
  }

  /// A box as the agent places things: points of the content when the side says where it sits, else pixels.
  static func place(_ r: Rect, side: Side, scale: Double?) -> String {
    guard let scale, let region = side.snapshot?.region else { return "\(r.x),\(r.y) \(r.width)x\(r.height) px" }
    return PointRect(
      x: region.x + Double(r.x) / scale, y: region.y + Double(r.y) / scale, width: Double(r.width) / scale,
      height: Double(r.height) / scale
    ).description
  }

  // MARK: Pixels

  static func delta(_ a: Color, _ b: Color) -> Float {
    var p = [a.b, a.g, a.r, 255]
    var q = [b.b, b.g, b.r, 255]
    return p.withUnsafeMutableBufferPointer { pp in q.withUnsafeMutableBufferPointer { qq in delta(pp.baseAddress!, qq.baseAddress!) } }
  }

  /// pixelmatch's perceived difference of two BGRA pixels (YIQ, weighted), 0...35215.
  @inline(__always) static func delta(_ p: UnsafePointer<UInt8>, _ q: UnsafePointer<UInt8>) -> Float {
    let b1 = Float(p[0]), g1 = Float(p[1]), r1 = Float(p[2])
    let b2 = Float(q[0]), g2 = Float(q[1]), r2 = Float(q[2])
    let y = (r1 - r2) * 0.29889531 + (g1 - g2) * 0.58662247 + (b1 - b2) * 0.11448223
    let i = (r1 - r2) * 0.59597799 - (g1 - g2) * 0.27417610 - (b1 - b2) * 0.32180189
    let q2 = (r1 - r2) * 0.21147017 - (g1 - g2) * 0.52261711 + (b1 - b2) * 0.31114694
    return 0.5053 * y * y + 0.299 * i * i + 0.1957 * q2 * q2
  }

  /// B's pixels that differ from A's moved by `shift`; pixels the move uncovers count as changed.
  static func changedMask(_ a: Bitmap, _ b: Bitmap, shift: (Int, Int), threshold: Float) -> [Bool] {
    let w = b.width
    let h = b.height
    var mask = [Bool](repeating: false, count: w * h)
    a.pixels.withUnsafeBufferPointer { pa in
      b.pixels.withUnsafeBufferPointer { pb in
        mask.withUnsafeMutableBufferPointer { m in
          for y in 0..<h {
            let sy = y - shift.1
            for x in 0..<w {
              let sx = x - shift.0
              guard sx >= 0, sy >= 0, sx < a.width, sy < a.height else {
                m[y * w + x] = true
                continue
              }
              if pa.baseAddress! + (sy * a.width + sx) * 4 == pb.baseAddress! + (y * w + x) * 4 { continue }
              let p = pa.baseAddress! + (sy * a.width + sx) * 4
              let q = pb.baseAddress! + (y * w + x) * 4
              if p[0] == q[0], p[1] == q[1], p[2] == q[2] { continue }
              if delta(p, q) > threshold { m[y * w + x] = true }
            }
          }
        }
      }
    }
    return mask
  }

  static func changedCount(_ a: Bitmap, _ b: Bitmap, shift: (Int, Int), threshold: Float, step: Int) -> Int {
    var n = 0
    a.pixels.withUnsafeBufferPointer { pa in
      b.pixels.withUnsafeBufferPointer { pb in
        for y in stride(from: 0, to: b.height, by: step) {
          for x in stride(from: 0, to: b.width, by: step) {
            let sx = x - shift.0
            let sy = y - shift.1
            guard sx >= 0, sy >= 0, sx < a.width, sy < a.height else {
              n += 1
              continue
            }
            if delta(pa.baseAddress! + (sy * a.width + sx) * 4, pb.baseAddress! + (y * b.width + x) * 4) > threshold {
              n += 1
            }
          }
        }
      }
    }
    return n
  }

  /// The shift (up to 64 px or a quarter of the picture) that best lines up A's row and column brightness with B's.
  static func globalShift(_ a: Bitmap, _ b: Bitmap) -> (Int, Int) {
    func profiles(_ p: Bitmap) -> (rows: [Float], columns: [Float]) {
      var rows = [Float](repeating: 0, count: p.height)
      var columns = [Float](repeating: 0, count: p.width)
      p.pixels.withUnsafeBufferPointer { px in
        for y in 0..<p.height {
          var sum: Float = 0
          for x in 0..<p.width {
            let i = (y * p.width + x) * 4
            let v = 0.114 * Float(px[i]) + 0.587 * Float(px[i + 1]) + 0.299 * Float(px[i + 2])
            sum += v
            columns[x] += v
          }
          rows[y] = sum / Float(max(p.width, 1))
        }
      }
      return (rows, columns.map { $0 / Float(max(p.height, 1)) })
    }
    let pa = profiles(a)
    let pb = profiles(b)
    func best(_ x: [Float], _ y: [Float]) -> Int {
      let n = min(x.count, y.count)
      guard n > 8 else { return 0 }
      let limit = min(64, n / 4)
      var best = (0, Float.infinity)
      for s in -limit...limit {
        var cost: Float = 0
        for i in limit..<(n - limit) { cost += abs(x[i - s] - y[i]) }
        if cost < best.1 - 1e-3 { best = (s, cost) }
      }
      return best.0
    }
    return (best(pa.columns, pb.columns), best(pa.rows, pb.rows))
  }

  /// Changed pixels grouped into boxes: 4 px cells joined across gaps of up to 8 px, each box the exact extent of
  /// its changed pixels. Top to bottom, then left to right.
  static func clusters(_ mask: [Bool], width: Int, height: Int) -> [Rect] {
    let cell = 4
    let cw = (width + cell - 1) / cell
    let ch = (height + cell - 1) / cell
    var cells = [Bool](repeating: false, count: cw * ch)
    for y in 0..<height {
      let row = y * width
      for x in 0..<width where mask[row + x] { cells[(y / cell) * cw + x / cell] = true }
    }
    var seen = [Bool](repeating: false, count: cw * ch)
    var boxes: [Rect] = []
    let reach = 2
    for start in 0..<(cw * ch) where cells[start] && !seen[start] {
      var stack = [start]
      seen[start] = true
      var minX = Int.max, minY = Int.max, maxX = Int.min, maxY = Int.min
      while let c = stack.popLast() {
        let cx = c % cw
        let cy = c / cw
        minX = min(minX, cx)
        maxX = max(maxX, cx)
        minY = min(minY, cy)
        maxY = max(maxY, cy)
        for ny in max(cy - reach, 0)...min(cy + reach, ch - 1) {
          for nx in max(cx - reach, 0)...min(cx + reach, cw - 1) {
            let n = ny * cw + nx
            if cells[n], !seen[n] {
              seen[n] = true
              stack.append(n)
            }
          }
        }
      }
      // Exact pixel extent inside the cells.
      let coarse = Rect(x: minX * cell, y: minY * cell, width: (maxX - minX + 1) * cell, height: (maxY - minY + 1) * cell)
        .clamped(width: width, height: height)
      var px0 = Int.max, py0 = Int.max, px1 = Int.min, py1 = Int.min
      for y in coarse.y..<coarse.maxY {
        for x in coarse.x..<coarse.maxX where mask[y * width + x] {
          px0 = min(px0, x)
          px1 = max(px1, x)
          py0 = min(py0, y)
          py1 = max(py1, y)
        }
      }
      if px1 >= px0 { boxes.append(Rect(x: px0, y: py0, width: px1 - px0 + 1, height: py1 - py0 + 1)) }
    }
    // Boxes that overlap become one.
    var merged = true
    while merged {
      merged = false
      outer: for i in 0..<boxes.count {
        for j in (i + 1)..<boxes.count where !boxes[i].insetBy(-2).intersection(boxes[j]).isEmpty {
          boxes[i] = boxes[i].union(boxes[j])
          boxes.remove(at: j)
          merged = true
          break outer
        }
      }
    }
    return boxes.sorted { abs($0.y - $1.y) > 8 ? $0.y < $1.y : $0.x < $1.x }
  }

  /// The most common colour on a box's outline: the background around what's inside.
  static func background(_ p: Bitmap, _ box: Rect) -> Color {
    let r = box.clamped(width: p.width, height: p.height)
    guard !r.isEmpty else { return .black }
    var counts: [Color: Int] = [:]
    for x in r.x..<r.maxX {
      counts[p.color(x, r.y), default: 0] += 1
      counts[p.color(x, r.maxY - 1), default: 0] += 1
    }
    for y in r.y..<r.maxY {
      counts[p.color(r.x, y), default: 0] += 1
      counts[p.color(r.maxX - 1, y), default: 0] += 1
    }
    return counts.max { $0.value < $1.value }?.key ?? .black
  }

  /// The extent of what differs from `bg` in `box` (nil: nothing).
  static func content(_ p: Bitmap, _ box: Rect, bg: Color, threshold: Float) -> Rect? {
    let r = box.clamped(width: p.width, height: p.height)
    guard !r.isEmpty else { return nil }
    var bgPixel = [bg.b, bg.g, bg.r, 255]
    var x0 = Int.max, y0 = Int.max, x1 = Int.min, y1 = Int.min
    p.pixels.withUnsafeBufferPointer { px in
      bgPixel.withUnsafeMutableBufferPointer { bgp in
        for y in r.y..<r.maxY {
          for x in r.x..<r.maxX where delta(px.baseAddress! + (y * p.width + x) * 4, bgp.baseAddress!) > threshold {
            x0 = min(x0, x)
            x1 = max(x1, x)
            y0 = min(y0, y)
            y1 = max(y1, y)
          }
        }
      }
    }
    return x1 >= x0 ? Rect(x: x0, y: y0, width: x1 - x0 + 1, height: y1 - y0 + 1) : nil
  }

  /// What a changed box is: something that moved or resized, a colour change, new or removed content, or
  /// different content of the same size.
  enum Verdict {
    case background(Color, Color)
    case appeared(Rect)
    case disappeared(Rect)
    case moved(dx: Int, dy: Int, changed: Bool)
    case resized(old: Rect, new: Rect)
    case colour(String)
    case content(Rect)
    case other

    func text(pt: (Int) -> String, size: (Int, Int) -> String) -> String {
      switch self {
      case .background(let a, let b): return "background \(a.hex) -> \(b.hex)"
      case .appeared(let r): return "appeared, \(size(r.width, r.height))"
      case .disappeared(let r): return "disappeared (was \(size(r.width, r.height)))"
      case .moved(let dx, let dy, let changed):
        var move: [String] = []
        if dx != 0 { move.append("\(pt(abs(dx))) \(dx > 0 ? "right" : "left")") }
        if dy != 0 { move.append("\(pt(abs(dy))) \(dy > 0 ? "down" : "up")") }
        return "moved " + move.joined(separator: " and ") + (changed ? ", and its content changed" : "")
      case .resized(let old, let new):
        var parts: [String] = []
        if new.x != old.x { parts.append("left edge \(new.x > old.x ? "+" : "-")\(pt(abs(new.x - old.x)))") }
        if new.y != old.y { parts.append("top edge \(new.y > old.y ? "+" : "-")\(pt(abs(new.y - old.y)))") }
        let dw = new.width - old.width
        let dh = new.height - old.height
        if dw != 0 { parts.append("\(pt(abs(dw))) \(dw > 0 ? "wider" : "narrower")") }
        if dh != 0 { parts.append("\(pt(abs(dh))) \(dh > 0 ? "taller" : "shorter")") }
        return parts.joined(separator: ", ") + ", now \(size(new.width, new.height))"
      case .colour(let change): return "colour \(change), same size"
      case .content(let r): return "content changed, same size (\(size(r.width, r.height)))"
      case .other: return "changed"
      }
    }
  }

  static func verdict(_ a: Bitmap, _ b: Bitmap, box: Rect, shift: (Int, Int), threshold: Float) -> Verdict {
    // Look a little around the box: a moved thing's old and new places are both in it, its edges too.
    let pad = 6
    let around = Rect(x: box.x - pad, y: box.y - pad, width: box.width + 2 * pad, height: box.height + 2 * pad)
      .clamped(width: b.width, height: b.height)
    let aBox = Rect(x: around.x - shift.0, y: around.y - shift.1, width: around.width, height: around.height)
    let bgA = background(a, aBox)
    let bgB = background(b, around)
    let ca = content(a, aBox, bg: bgA, threshold: threshold)
      .map { Rect(x: $0.x + shift.0, y: $0.y + shift.1, width: $0.width, height: $0.height) }
    let cb = content(b, around, bg: bgB, threshold: threshold)
    if bgA != bgB, ca == nil || cb == nil || ca == cb { return .background(bgA, bgB) }
    guard let ca else { return cb.map { .appeared($0) } ?? .other }
    guard let cb else { return .disappeared(ca) }
    if ca != cb {
      if ca.width == cb.width && ca.height == cb.height {
        // The same picture moved, or something else in a new place.
        let movedA = a.cropped(Rect(x: ca.x - shift.0, y: ca.y - shift.1, width: ca.width, height: ca.height))
        let movedB = b.cropped(cb)
        let changed = changedCount(movedA, movedB, shift: (0, 0), threshold: threshold, step: 1) > ca.width * ca.height / 50
        return .moved(dx: cb.x - ca.x, dy: cb.y - ca.y, changed: changed)
      }
      return .resized(old: ca, new: cb)
    }
    // Same extent: a colour change when the changed pixels map one colour to another.
    var pairs: [String: Int] = [:]
    var total = 0
    for y in box.y..<box.maxY {
      for x in box.x..<box.maxX {
        let sa = a.color(min(max(x - shift.0, 0), a.width - 1), min(max(y - shift.1, 0), a.height - 1))
        let sb = b.color(x, y)
        guard sa != sb else { continue }
        pairs["\(sa.hex) -> \(sb.hex)", default: 0] += 1
        total += 1
      }
    }
    if let top = pairs.max(by: { $0.value < $1.value }), total > 0, Double(top.value) / Double(total) > 0.6 {
      return .colour(top.key)
    }
    return .content(cb)
  }

  // MARK: Elements

  /// The smallest element around the box's centre.
  static func element(at box: Rect, in side: Side) -> (role: String, name: String)? {
    guard let snap = side.snapshot, let scale = side.scale, !snap.elements.isEmpty else { return nil }
    let cx = snap.region.x + (Double(box.x) + Double(box.width) / 2) / scale
    let cy = snap.region.y + (Double(box.y) + Double(box.height) / 2) / scale
    let around = snap.elements.filter { cx >= $0.x && cy >= $0.y && cx <= $0.x + $0.width && cy <= $0.y + $0.height }
    let e = around.min { $0.width * $0.height < $1.width * $1.height }
    return e.map { ($0.role, "\($0.role)\($0.label.isEmpty ? "" : " " + quotedLabel($0.label))") }
  }

  /// Elements matched by role and label: moved, resized, values changed, added and removed.
  static func elementDiff(_ a: [UIElement]?, _ b: [UIElement]?) -> [String] {
    guard let a, let b else { return [] }
    func key(_ e: UIElement) -> String { "\(e.role)|\(e.label)" }
    var bByKey: [String: [UIElement]] = [:]
    for e in b { bByKey[key(e), default: []].append(e) }
    var out: [String] = []
    var used = Set<String>()
    for e in a {
      let k = key(e)
      guard var list = bByKey[k], !list.isEmpty else {
        out.append("removed \(e.role) \(quotedLabel(e.label)) at \(fmtPt(e.x)),\(fmtPt(e.y))")
        continue
      }
      let match = list.removeFirst()
      bByKey[k] = list
      used.insert(k)
      var changes: [String] = []
      if abs(match.x - e.x) >= 0.5 || abs(match.y - e.y) >= 0.5 {
        changes.append("moved \(fmtPt(e.x)),\(fmtPt(e.y)) -> \(fmtPt(match.x)),\(fmtPt(match.y))")
      }
      if abs(match.width - e.width) >= 0.5 || abs(match.height - e.height) >= 0.5 {
        changes.append("size \(fmtPt(e.width))x\(fmtPt(e.height)) -> \(fmtPt(match.width))x\(fmtPt(match.height))")
      }
      if match.value != e.value { changes.append("value \(quotedLabel(e.value)) -> \(quotedLabel(match.value))") }
      if match.enabled != e.enabled { changes.append(match.enabled ? "enabled" : "disabled") }
      if !changes.isEmpty { out.append("\(e.role) \(quotedLabel(e.label)): " + changes.joined(separator: ", ")) }
    }
    // A removed and an added element of the same role in the same place: its label changed.
    var added = bByKey.values.flatMap { $0 }.sorted { ($0.y, $0.x) < ($1.y, $1.x) }
    var result: [String] = []
    for line in out {
      guard line.hasPrefix("removed "),
        let old = a.first(where: { line == "removed \($0.role) \(quotedLabel($0.label)) at \(fmtPt($0.x)),\(fmtPt($0.y))" }),
        let i = added.firstIndex(where: { $0.role == old.role && abs($0.x - old.x) < 0.5 && abs($0.y - old.y) < 0.5 })
      else {
        result.append(line)
        continue
      }
      result.append("\(old.role) \(quotedLabel(old.label)) -> \(quotedLabel(added[i].label))")
      added.remove(at: i)
    }
    for e in added { result.append("added \(e.role) \(quotedLabel(e.label)) at \(fmtPt(e.x)),\(fmtPt(e.y)) \(fmtPt(e.width))x\(fmtPt(e.height))") }
    return result
  }

  // MARK: Images

  /// A thumbnail with the regions numbered, then before, after and diff for each region, enlarged.
  static func pairsImage(
    _ a: Bitmap, _ b: Bitmap, regions: [Region], shift: (Int, Int), threshold: Float, names: (String, String)
  ) -> Bitmap {
    let margin = Sheet.margin
    let gap = Sheet.gap
    let maxWidth = Sheet.maxSide
    // The thumbnail.
    let thumbScale = min(1, Double(maxWidth - 2 * margin) / Double(b.width), 360 / Double(b.height))
    var thumb = b.scaled(by: thumbScale)
    for (n, r) in regions.prefix(12).enumerated() {
      let box = Rect(
        x: Int(Double(r.rect.x) * thumbScale) - 2, y: Int(Double(r.rect.y) * thumbScale) - 2,
        width: max(Int(Double(r.rect.width) * thumbScale), 1) + 4, height: max(Int(Double(r.rect.height) * thumbScale), 1) + 4)
      thumb.stroke(box, .changed, thickness: 2)
      thumb.label("\(n + 1)", at: max(box.x, 0), max(box.y - 18, 0), .white, background: .changed, scale: 2, padding: 2)
    }
    // Each region: before | after | diff.
    var rows: [(Bitmap, Bitmap, Bitmap, Int)] = []
    // Rows share the height left under the thumbnail.
    let shownRegions = min(regions.count, 12)
    let left = Sheet.maxSide - 2 * margin - 2 * Sheet.labelHeight - thumb.height - gap - 20
    let rowLimit = max(70, min(260, left / max(shownRegions, 1) - Sheet.labelHeight - gap))
    for (n, r) in regions.prefix(12).enumerated() {
      let pad = 12
      let box = Rect(x: r.rect.x - pad, y: r.rect.y - pad, width: r.rect.width + 2 * pad, height: r.rect.height + 2 * pad)
        .clamped(width: b.width, height: b.height)
      let aBox = Rect(x: box.x - shift.0, y: box.y - shift.1, width: box.width, height: box.height)
      let cellWidth = (maxWidth - 2 * margin - 2 * gap) / 3
      var factor = min(8, Double(cellWidth) / Double(box.width), Double(rowLimit) / Double(box.height))
      if factor >= 1 { factor = factor.rounded(.down) }
      let w = max(1, Int(Double(box.width) * factor))
      let h = max(1, Int(Double(box.height) * factor))
      let before = a.cropped(aBox).scaled(width: w, height: h)
      let after = b.cropped(box).scaled(width: w, height: h)
      var diff = before
      diff.tint(.page, amount: 0.6)
      let mask = changedMask(a.cropped(aBox), b.cropped(box), shift: (0, 0), threshold: threshold)
      for y in 0..<h {
        for x in 0..<w {
          let sx = min(Int(Double(x) / factor), box.width - 1)
          let sy = min(Int(Double(y) / factor), box.height - 1)
          if sy * box.width + sx < mask.count, mask[sy * box.width + sx] { diff.set(x, y, .changed) }
        }
      }
      rows.append((before, after, diff, n + 1))
    }
    let label = Sheet.labelHeight
    var height = margin + label + thumb.height + gap
    var drawn = 0
    for row in rows {
      let rowHeight = label + row.0.height + gap
      if height + rowHeight > Sheet.maxSide || maxWidth * (height + rowHeight) > Sheet.maxArea * 13 / 10 { break }
      height += rowHeight
      drawn += 1
    }
    height += margin + (drawn < regions.count ? 20 : 0)
    let width = min(maxWidth, max(thumb.width + 2 * margin, rows.prefix(drawn).map { 3 * $0.0.width + 2 * gap + 2 * margin }.max() ?? 0, 600))
    var page = Bitmap(width: width, height: height, fill: .page)
    page.text("\(names.1) against \(names.0)" + (regions.isEmpty ? ": no changes" : ""), at: margin, margin, .label)
    var y = margin + label
    page.draw(thumb, at: margin, y)
    y += thumb.height + gap
    for row in rows.prefix(drawn) {
      page.text("\(row.3). before", at: margin, y, .label)
      page.text("after", at: margin + row.0.width + gap, y, .label)
      page.text("diff", at: margin + 2 * (row.0.width + gap), y, .changed)
      y += label
      page.draw(row.0, at: margin, y)
      page.draw(row.1, at: margin + row.0.width + gap, y)
      page.draw(row.2, at: margin + 2 * (row.0.width + gap), y)
      y += row.0.height + gap
    }
    if drawn < rows.count || regions.count > 12 {
      page.text("regions \(drawn + 1)-\(regions.count) not drawn (compare a region to see them)", at: margin, height - margin - 14, .dim)
    }
    return page
  }

  static func diffImage(_ a: Bitmap, _ b: Bitmap, mask: [Bool]) -> Bitmap {
    var out = a
    out.tint(.page, amount: 0.7)
    for y in 0..<out.height { for x in 0..<out.width where mask[y * out.width + x] { out.set(x, y, .changed) } }
    return Sheet.fit(out).0
  }

  static func onionImage(_ a: Bitmap, _ b: Bitmap) -> Bitmap {
    var out = a
    for i in stride(from: 0, to: out.pixels.count, by: 4) {
      for c in 0..<3 { out.pixels[i + c] = UInt8((Int(a.pixels[i + c]) + Int(b.pixels[i + c])) / 2) }
    }
    return Sheet.fit(out).0
  }

  static func splitImage(_ a: Bitmap, _ b: Bitmap) -> Bitmap {
    var out = a
    let half = out.width / 2
    out.draw(b.cropped(Rect(x: half, y: 0, width: b.width - half, height: b.height)), at: half, 0)
    out.fill(Rect(x: half - 1, y: 0, width: 2, height: out.height), .changed)
    return Sheet.fit(out).0
  }
}

// MARK: - Two captures

extension Compare {
  /// Two captures of the same interaction (before and after a change, or on two hosts): timing, motion and sound,
  /// with both motion curves on one chart, and A's and B's frames in rows at the same times when both kept them.
  public static func captures(
    _ a: CaptureSummary, _ b: CaptureSummary, framesA: [Bitmap]?, framesB: [Bitmap]?, names: (String, String)
  ) -> (lines: [String], image: Bitmap) {
    var lines: [String] = []
    func t(_ v: Double?) -> String { v.map { ms(Int64($0 * 1000)) + " ms" } ?? "never" }
    func delta(_ x: Double?, _ y: Double?, _ what: String) -> String? {
      guard let x, let y else { return nil }
      let d = y - x
      guard abs(d) >= 1 else { return "\(what) the same" }
      return "B \(what) \(Int(abs(d).rounded())) ms \(d > 0 ? "later" : "earlier")"
    }
    var head = "ok compare captures: A first change \(t(a.firstChange)), settled \(t(a.settled)); B first change \(t(b.firstChange)), settled \(t(b.settled))"
    if a.stillMoving || b.stillMoving { head += " (\(a.stillMoving ? "A" : "B") still changing at the end)" }
    lines.append(head)
    let timing = [delta(a.firstChange, b.firstChange, "starts"), delta(a.settled, b.settled, "settles")].compactMap { $0 }
    if !timing.isEmpty { lines.append(timing.joined(separator: ", ")) }
    func gaps(_ s: CaptureSummary) -> String {
      guard !s.gaps.isEmpty else { return "none" }
      let sorted = s.gaps.sorted()
      let median = sorted[sorted.count / 2]
      let long = s.gaps.filter { $0 > median * 1.6 }.count
      return String(format: "median %.1f ms", median) + (long > 0 ? ", \(long) long" : "")
    }
    lines.append("frame gaps: A \(gaps(a)); B \(gaps(b))")
    func motion(_ m: CaptureSummary.MotionSummary?) -> String {
      guard let m else { return "no motion" }
      var text = m.kind == "move" ? "moved \(fmtPt(m.dx)),\(fmtPt(m.dy)) pt" : "changed in place"
      if let curve = m.curve { text += ", " + curve + (m.error.map { String(format: " (rms %.0f%%)", $0 * 100) } ?? "") }
      let over = (m.samples.map { $0[1] }.max() ?? 1) - 1
      if m.kind == "move", over > 0.02 { text += ", overshoots \(fmtPt(over * hypot(m.dx, m.dy))) pt" }
      return text
    }
    lines.append("motion: A \(motion(a.motion)); B \(motion(b.motion))")
    if !a.sounds.isEmpty || !b.sounds.isEmpty {
      var pairs: [String] = []
      for (n, sa) in a.sounds.prefix(8).enumerated() {
        guard let sb = b.sounds.min(by: { abs($0.time - sa.time) < abs($1.time - sa.time) }) else {
          pairs.append("A's sound \(n + 1) at \(t(sa.time)) is missing in B")
          continue
        }
        let d = sb.time - sa.time
        pairs.append(abs(d) < 1 ? "sound at \(t(sa.time)) the same" : "sound at \(t(sa.time)) moved \(Int(abs(d).rounded())) ms \(d > 0 ? "later" : "earlier")")
      }
      if b.sounds.count > a.sounds.count { pairs.append("B has \(b.sounds.count - a.sounds.count) more sound(s)") }
      lines.append("sound: " + pairs.joined(separator: "; "))
    }

    // The chart: progress against time, A in blue, B in orange.
    let margin = Sheet.margin
    let width = 1200
    let chartHeight = 300
    let left = margin + 60
    let right = width - margin
    let span = max(a.span, b.span, 1)
    let chartTop = margin + Sheet.labelHeight + 4
    var parts: [Bitmap] = []
    var chart = Bitmap(width: width, height: chartTop + chartHeight + 40, fill: .page)
    chart.text("\(names.1) against \(names.0): motion progress over time (A blue, B orange)", at: margin, margin, .label)
    let minP = -0.2
    let maxP = 1.3
    func px(_ ms: Double) -> Int { left + Int(ms / span * Double(right - left)) }
    func py(_ p: Double) -> Int { chartTop + Int((maxP - min(max(p, minP), maxP)) / (maxP - minP) * Double(chartHeight)) }
    chart.fill(Rect(x: left, y: chartTop, width: right - left, height: chartHeight), .panel)
    for p in [0.0, 1.0] {
      chart.fill(Rect(x: left, y: py(p), width: right - left, height: 1), .dim)
      chart.text(p == 0 ? "start" : "end", at: margin, py(p) - 7, .dim)
    }
    let tickStep = [10.0, 20, 50, 100, 200, 500, 1000, 2000].first { span / $0 <= 12 } ?? 5000
    var tick = 0.0
    while tick <= span {
      chart.fill(Rect(x: px(tick), y: chartTop + chartHeight, width: 1, height: 6), .label)
      chart.text("+\(Int(tick))", at: px(tick) - 10, chartTop + chartHeight + 10, .label)
      tick += tickStep
    }
    for (summary, color) in [(a, Color(hex: 0x64D2FF)), (b, Color(hex: 0xFF9F0A))] {
      guard let samples = summary.motion?.samples, samples.count > 1 else { continue }
      for (p, q) in zip(samples, samples.dropFirst()) {
        chart.line(from: (px(max(p[0], 0)), py(p[1])), to: (px(max(q[0], 0)), py(q[1])), color, thickness: 2)
      }
      for p in samples { chart.fill(Rect(x: px(max(p[0], 0)) - 2, y: py(p[1]) - 2, width: 5, height: 5), color) }
    }
    parts.append(chart)

    // Frames: A's row over B's, at A's times.
    if let framesA, let framesB, !framesA.isEmpty, !framesB.isEmpty {
      let shown = Array(zip(a.cells, framesA).prefix(8))
      let n = shown.count
      let cellWidth = (width - 2 * margin - (n - 1) * Sheet.gap) / max(n, 1)
      func fitted(_ p: Bitmap) -> Bitmap {
        let s = min(Double(cellWidth) / Double(p.width), 160 / Double(p.height))
        return p.scaled(width: max(1, Int(Double(p.width) * s)), height: max(1, Int(Double(p.height) * s)))
      }
      let rowA = shown.map { fitted($0.1) }
      let rowB = shown.map { cell, _ in
        fitted(framesB[min(b.cells.lastIndex { $0.time <= cell.time } ?? 0, framesB.count - 1)])
      }
      let label = Sheet.labelHeight
      let hA = rowA.map(\.height).max() ?? 0
      let hB = rowB.map(\.height).max() ?? 0
      var frames = Bitmap(width: width, height: 2 * label + hA + hB + Sheet.gap + margin, fill: .page)
      for (i, (cell, _)) in shown.enumerated() {
        let x = margin + i * (cellWidth + Sheet.gap)
        frames.text("A " + (cell.before ? "before" : t(cell.time)), at: x, 0, Color(hex: 0x64D2FF))
        frames.draw(rowA[i], at: x, label)
        frames.text("B", at: x, label + hA + Sheet.gap / 2, Color(hex: 0xFF9F0A))
        frames.draw(rowB[i], at: x, 2 * label + hA + Sheet.gap / 2)
      }
      parts.append(frames)
    }
    let total = parts.reduce(0) { $0 + $1.height + Sheet.gap }
    var image = Bitmap(width: parts.map(\.width).max() ?? width, height: total, fill: .page)
    var y = 0
    for p in parts {
      image.draw(p, at: 0, y)
      y += p.height + Sheet.gap
    }
    return (lines, Sheet.fit(image).0)
  }
}

// MARK: - Measuring

/// The numbers a designer checks on a screen, from its elements and pixels: padding inside elements, spacing
/// between neighbours, edges that almost line up, and colours.
public enum Measure {
  public static func run(picture: Bitmap, snapshot: Snapshot, only: [String] = []) -> [String] {
    let scale = Double(picture.width) / max(snapshot.region.width, 1)
    let threshold = Float(35215 * 0.05 * 0.05)
    var elements = snapshot.elements.filter { $0.width >= 2 && $0.height >= 2 }
    if !only.isEmpty {
      elements = elements.filter { e in only.contains { e.label.localizedCaseInsensitiveContains($0) } }
    }
    func px(_ e: UIElement) -> Rect {
      Rect(
        x: Int(((e.x - snapshot.region.x) * scale).rounded()), y: Int(((e.y - snapshot.region.y) * scale).rounded()),
        width: Int((e.width * scale).rounded()), height: Int((e.height * scale).rounded()))
    }
    func name(_ e: UIElement) -> String { "\(e.role)\(e.label.isEmpty ? "" : " " + quotedLabel(e.label))" }
    var lines = ["ok measure \(elements.count) element\(elements.count == 1 ? "" : "s") (from their frames and the pixels inside them)"]

    // Inside each element: its background, what's drawn on it, and the padding around that.
    for e in elements.prefix(40) {
      let r = px(e).clamped(width: picture.width, height: picture.height)
      guard r.width >= 4, r.height >= 4 else { continue }
      // Inside the border (a point of it), its most common colour.
      let border = max(1, Int((1.5 * scale).rounded()))
      let inner = r.insetBy(border)
      guard inner.width >= 2, inner.height >= 2 else { continue }
      let bg = Self.mostCommon(picture, inner)
      var line = "\(name(e)) \(fmtPt(e.x)),\(fmtPt(e.y)) \(fmtPt(e.width))x\(fmtPt(e.height)) pt: background \(bg.hex)"
      let edge = Compare.background(picture, r)
      if edge != bg, Compare.delta(edge, bg) > threshold { line += ", border \(edge.hex)" }
      if let c = Compare.content(picture, inner, bg: bg, threshold: threshold) {
        let l = Double(c.x - r.x) / scale
        let t = Double(c.y - r.y) / scale
        let rr = Double(r.maxX - c.maxX) / scale
        let b = Double(r.maxY - c.maxY) / scale
        line += ", content \(fmtPt(Double(c.width) / scale))x\(fmtPt(Double(c.height) / scale)) pt, padding l \(fmtPt(l)) r \(fmtPt(rr)) t \(fmtPt(t)) b \(fmtPt(b))"
        // Meant to be centred, a little off.
        let off = abs(l - rr) / 2
        if off >= 0.5, off <= 3, min(l, rr) >= 4 { line += " (off centre by \(fmtPt(off)) pt)" }
        if let ink = ink(picture, c, bg: bg) { line += ", ink \(ink.hex)" }
      }
      if !e.enabled { line += ", disabled" }
      lines.append(line)
    }

    // Neighbours: the gap to the nearest element to the right and below (overlapping by half or more).
    var spacing: [String] = []
    for e in elements {
      let right = elements.filter {
        $0.x >= e.x + e.width - 0.5 && overlap($0.y, $0.height, e.y, e.height) >= min($0.height, e.height) / 2
      }.min { $0.x < $1.x }
      if let n = right { spacing.append("\(name(e)) -> \(name(n)): \(fmtPt(n.x - e.x - e.width)) pt across") }
      let below = elements.filter {
        $0.y >= e.y + e.height - 0.5 && overlap($0.x, $0.width, e.x, e.width) >= min($0.width, e.width) / 2
      }.min { $0.y < $1.y }
      if let n = below { spacing.append("\(name(e)) -> \(name(n)): \(fmtPt(n.y - e.y - e.height)) pt down") }
    }
    if !spacing.isEmpty {
      lines.append("spacing:")
      lines += spacing.prefix(40).map { "  " + $0 }
    }

    // Edges that line up, and ones that almost do (off by up to 2 pt).
    var aligned: [String] = []
    var near: [String] = []
    for (edge, value) in [("left", { (e: UIElement) in e.x }), ("right", { $0.x + $0.width }), ("top", { $0.y }), ("centre x", { $0.x + $0.width / 2 })] {
      let sorted = elements.sorted { value($0) < value($1) }
      var group: [UIElement] = []
      func flush() {
        if group.count >= 2 { aligned.append("\(edge) \(fmtPt(value(group[0]))): " + group.prefix(5).map(name).joined(separator: ", ")) }
        group = []
      }
      for e in sorted {
        if let first = group.first, abs(value(e) - value(first)) > 0.25 { flush() }
        group.append(e)
      }
      flush()
      for (x, y) in zip(sorted, sorted.dropFirst()) {
        let d = abs(value(y) - value(x))
        if d > 0.25, d <= 2 { near.append("\(edge): \(name(x)) \(fmtPt(value(x))) vs \(name(y)) \(fmtPt(value(y))) (off by \(fmtPt(d)) pt)") }
      }
    }
    if !aligned.isEmpty {
      lines.append("aligned:")
      lines += aligned.prefix(20).map { "  " + $0 }
    }
    if !near.isEmpty {
      lines.append("almost aligned:")
      lines += near.prefix(20).map { "  " + $0 }
    }
    return lines
  }

  static func mostCommon(_ p: Bitmap, _ rect: Rect) -> Color {
    var counts: [Color: Int] = [:]
    let r = rect.clamped(width: p.width, height: p.height)
    let step = max(1, Int(sqrt(Double(r.area) / 20_000)))
    for y in stride(from: r.y, to: r.maxY, by: step) { for x in stride(from: r.x, to: r.maxX, by: step) { counts[p.color(x, y), default: 0] += 1 } }
    return counts.max { $0.value < $1.value }?.key ?? .black
  }

  static func overlap(_ a: Double, _ al: Double, _ b: Double, _ bl: Double) -> Double {
    max(0, min(a + al, b + bl) - max(a, b))
  }

  /// The most common colour in `rect` that isn't the background: text or an icon's colour.
  static func ink(_ p: Bitmap, _ rect: Rect, bg: Color) -> Color? {
    var counts: [Color: Int] = [:]
    let r = rect.clamped(width: p.width, height: p.height)
    guard !r.isEmpty else { return nil }
    for y in r.y..<r.maxY { for x in r.x..<r.maxX { let c = p.color(x, y); if c != bg { counts[c, default: 0] += 1 } } }
    return counts.max { $0.value < $1.value }?.key
  }
}
