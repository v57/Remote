import Foundation

/// Lays pictures out on pages an agent can read: Claude scales images down past about 1568 px on the long side or
/// about 1.15 megapixels, so a page stays within both, and more pictures go onto more pages instead of shrinking
/// until text blurs.
public enum Sheet {
  public static let maxSide = 1568
  public static let maxArea = 1_150_000
  static let margin = 12
  static let gap = 10
  static let labelScale = 2
  static var labelHeight: Int { PixelFont.glyphHeight * labelScale + 6 }

  public struct Cell {
    public var picture: Bitmap
    public var label: String
    /// Drawn with an accent frame (the frame a trigger happened in, a match).
    public var highlight: Bool
    public init(picture: Bitmap, label: String, highlight: Bool = false) {
      self.picture = picture
      self.label = label
      self.highlight = highlight
    }
  }

  public struct Layout: Equatable {
    public var scale: Double
    public var columns: Int
    public var rowsPerPage: Int
    public var pages: Int
  }

  /// The largest scale (at most `preferred`, at least `minimum` unless one cell can't fit otherwise) at which
  /// `count` cells of `size` fit on the fewest pages.
  public static func layout(
    count: Int, size: Size, title: Bool, preferred: Double = 1, minimum: Double = 0.5
  ) -> Layout {
    let header = title ? labelHeight + gap : 0
    func fit(_ s: Double) -> Layout {
      let cw = max(1, Int(Double(size.width) * s))
      let ch = max(1, Int(Double(size.height) * s)) + labelHeight
      let columns = max(1, min(count, (maxSide - 2 * margin + gap) / (cw + gap)))
      let width = columns * (cw + gap) - gap + 2 * margin
      let maxHeight = min(maxSide, maxArea / max(width, 1))
      let rows = max(1, (maxHeight - 2 * margin - header + gap) / (ch + gap))
      let perPage = columns * rows
      return Layout(scale: s, columns: columns, rowsPerPage: rows, pages: (count + perPage - 1) / perPage)
    }
    // The biggest a single cell may be.
    let longest = Double(max(size.width, size.height + labelHeight))
    var s = min(preferred, Double(maxSide - 2 * margin) / longest)
    let areaLimit = sqrt(Double(maxArea) * 0.9 / Double(max(size.width * (size.height + labelHeight), 1)))
    s = min(s, areaLimit)
    var best = fit(s)
    let floor = min(minimum, s)
    while best.pages > 1, s * 0.9 >= floor {
      s *= 0.9
      let candidate = fit(s)
      if candidate.pages < best.pages || candidate.pages == 1 { best = candidate }
      if candidate.pages == 1 { break }
    }
    return best
  }

  /// The cells on pages, each with `title` at the top.
  public static func pages(_ cells: [Cell], title: String?, preferred: Double = 1, minimum: Double = 0.5) -> (
    pages: [Bitmap], layout: Layout
  ) {
    guard !cells.isEmpty else { return ([], Layout(scale: 1, columns: 0, rowsPerPage: 0, pages: 0)) }
    let size = Size(
      width: cells.map(\.picture.width).max() ?? 1, height: cells.map(\.picture.height).max() ?? 1)
    let layout = layout(count: cells.count, size: size, title: title != nil, preferred: preferred, minimum: minimum)
    let cw = max(1, Int(Double(size.width) * layout.scale))
    let chPicture = max(1, Int(Double(size.height) * layout.scale))
    let ch = chPicture + labelHeight
    let header = title != nil ? labelHeight + gap : 0
    var pages: [Bitmap] = []
    let perPage = layout.columns * layout.rowsPerPage
    for start in stride(from: 0, to: cells.count, by: perPage) {
      let pageCells = Array(cells[start..<min(start + perPage, cells.count)])
      let columns = min(layout.columns, pageCells.count)
      let rows = (pageCells.count + columns - 1) / columns
      let width = max(columns * (cw + gap) - gap + 2 * margin, title.map { PixelFont.size($0).width + 2 * margin } ?? 0)
      let height = rows * (ch + gap) - gap + 2 * margin + header
      var page = Bitmap(width: min(width, maxSide), height: height, fill: .page)
      if var title {
        if pages.count > 0 || cells.count > perPage {
          title += "  (page \(pages.count + 1) of \(layout.pages))"
        }
        page.text(title, at: margin, margin + 2, .label, scale: labelScale)
      }
      for (n, cell) in pageCells.enumerated() {
        let x = margin + (n % columns) * (cw + gap)
        let y = margin + header + (n / columns) * (ch + gap)
        let w = Int(Double(cell.picture.width) * layout.scale)
        let h = Int(Double(cell.picture.height) * layout.scale)
        let picture = cell.picture.scaled(width: max(w, 1), height: max(h, 1))
        page.fill(Rect(x: x, y: y, width: cw, height: chPicture), .panel)
        page.draw(picture, at: x, y)
        if cell.highlight { page.stroke(Rect(x: x - 2, y: y - 2, width: w + 4, height: h + 4), .marker, thickness: 2) }
        page.text(cell.label, at: x, y + chPicture + 4, cell.highlight ? .marker : .label, scale: labelScale)
      }
      pages.append(page)
    }
    return (pages, layout)
  }

  /// One picture made to fit a page (scaled down only when it must), with its scale.
  public static func fit(_ picture: Bitmap, preferred: Double = 1, maxSide limit: Int? = nil) -> (Bitmap, Double) {
    var s = preferred
    let longest = Double(max(picture.width, picture.height))
    // A limit beyond the agent's (`max 4000`, for measuring) is the caller's choice.
    s = min(s, Double(limit ?? maxSide) / longest)
    if limit == nil || limit! <= maxSide { s = min(s, sqrt(Double(maxArea) / Double(max(picture.width * picture.height, 1)))) }
    if abs(s - 1) < 0.001 { return (picture, 1) }
    return (picture.scaled(by: s), s)
  }
}
