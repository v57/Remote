import Foundation
import RemoteCore

/// One exact still: the part asked for, scaled only when it must be, with a coordinate grid when asked.
public enum ShotReport {
  public struct Input {
    /// The whole frame and its pixels per point.
    public var frame: Bitmap
    public var scale: Double
    public var area: Rect
    public var areaNote: String?
    public var options: Job.Shot
    /// When the frame reached the screen, from the moment asked for (or nil: the newest frame), and a note.
    public var frameTime: Int64?
    public var timeNote: String?
    public var elements: [UIElement]?
    public var contentSize: (width: Double, height: Double)

    public init(frame: Bitmap, scale: Double, area: Rect, options: Job.Shot, contentSize: (width: Double, height: Double)) {
      self.frame = frame
      self.scale = scale
      self.area = area
      self.options = options
      self.contentSize = contentSize
    }
  }

  public static func make(_ input: Input) -> (lines: [String], parts: [(String, Data)]) {
    let crop = input.frame.cropped(input.area)
    let preferred = input.options.scale ?? (input.options.maxSide == nil ? Job.Shot.defaultScale : 1)
    let (picture, factor) = Sheet.fit(crop, preferred: preferred, maxSide: input.options.maxSide)
    var out = picture
    if input.options.grid { drawGrid(on: &out, area: input.area, pixelScale: input.scale, factor: factor) }
    let points = PointRect(
      x: Double(input.area.x) / input.scale, y: Double(input.area.y) / input.scale,
      width: Double(input.area.width) / input.scale, height: Double(input.area.height) / input.scale)
    var line = "ok shot \(out.width)x\(out.height) px region \(points)"
    if let note = input.areaNote { line += " of \(note)" }
    line += " (content \(fmtPt(input.contentSize.width))x\(fmtPt(input.contentSize.height)) pt at \(fmtPt(input.scale))x)"
    if let t = input.frameTime { line += ", frame \(ms(t)) ms" }
    if abs(factor - 1) > 0.001 {
      line += String(format: ", scaled %.2fx", factor)
      if factor < 1 { line += " (crop a region for full detail)" }
    }
    var lines = [line]
    if let note = input.timeNote { lines.append(note) }
    var parts: [(String, Data)] = [("shot.png", PNG.encode(out))]
    if input.options.elements, let elements = input.elements {
      let snapshot = Snapshot(
        width: input.contentSize.width, height: input.contentSize.height, scale: input.scale, region: points,
        elements: elements)
      if let json = try? JSONEncoder().encode(snapshot) { parts.append(("elements.json", json)) }
    }
    return (lines, parts)
  }

  /// Lines every 10, 20, 50, 100 … points, so about 4 to 12 cross the picture, labelled in points of the content.
  static func drawGrid(on picture: inout Bitmap, area: Rect, pixelScale: Double, factor: Double) {
    let widthPt = Double(area.width) / pixelScale
    let step = [5.0, 10, 20, 25, 50, 100, 200, 250, 500, 1000].first { widthPt / $0 <= 12 } ?? 2000
    let originX = Double(area.x) / pixelScale
    let originY = Double(area.y) / pixelScale
    let toPixels = pixelScale * factor
    let color = Color.accent.with(alpha: 140)
    var v = (originX / step).rounded(.up) * step
    while (v - originX) * toPixels < Double(picture.width) {
      let x = Int(((v - originX) * toPixels).rounded())
      picture.fill(Rect(x: x, y: 0, width: 1, height: picture.height), color)
      picture.label(fmtPt(v), at: x + 2, 2, .white, background: Color.accent.with(alpha: 200), scale: 2, padding: 2)
      v += step
    }
    v = (originY / step).rounded(.up) * step
    while (v - originY) * toPixels < Double(picture.height) {
      let y = Int(((v - originY) * toPixels).rounded())
      picture.fill(Rect(x: 0, y: y, width: picture.width, height: 1), color)
      picture.label(fmtPt(v), at: 2, y + 2, .white, background: Color.accent.with(alpha: 200), scale: 2, padding: 2)
      v += step
    }
  }
}

/// What a shot saw besides its pixels, kept beside baselines: the content's size and scale, the region, and the
/// elements (frames in points of the content).
public struct Snapshot: Codable, Sendable {
  public var width: Double
  public var height: Double
  public var scale: Double
  public var region: PointRect
  public var elements: [UIElement]
  public init(width: Double, height: Double, scale: Double, region: PointRect, elements: [UIElement]) {
    self.width = width
    self.height = height
    self.scale = scale
    self.region = region
    self.elements = elements
  }
}

/// The elements as lines an agent reads: `@3 button "Save" 1140,730 120x32 pt`, indented by nesting.
public func elementLines(_ elements: [UIElement]) -> [String] {
  elements.enumerated().map { n, e in
    var line = String(repeating: "  ", count: min(e.depth, 12)) + "@\(n) \(e.role)"
    if !e.label.isEmpty { line += " " + quotedLabel(e.label) }
    if !e.value.isEmpty { line += " value=" + quotedLabel(e.value.replacingOccurrences(of: "\n", with: " ")) }
    line += " \(fmtPt(e.x)),\(fmtPt(e.y)) \(fmtPt(e.width))x\(fmtPt(e.height)) pt"
    if !e.enabled { line += " disabled" }
    return line
  }
}
