import Foundation
import RemoteCore

/// One word of a command line: quoted words keep spaces and name elements (`"Save"`).
public struct Token: Sendable, Equatable {
  public var text: String
  public var quoted: Bool
  public init(_ text: String, quoted: Bool = false) {
    self.text = text
    self.quoted = quoted
  }

  /// Splits a line on spaces; `"..."` is one word with `\"`, `\\`, `\n` and `\t` escapes.
  public static func split(_ line: String) throws(InspectError) -> [Token] {
    var tokens: [Token] = []
    var current = ""
    var inQuotes = false
    var escaping = false
    var hadQuotes = false
    for c in line {
      if inQuotes {
        if escaping {
          switch c {
          case "n": current.append("\n")
          case "t": current.append("\t")
          case "r": current.append("\r")
          case "\"": current.append("\"")
          case "\\": current.append("\\")
          default: throw InspectError("unknown escape \\\(c)")
          }
          escaping = false
        } else if c == "\\" {
          escaping = true
        } else if c == "\"" {
          inQuotes = false
        } else {
          current.append(c)
        }
      } else if c == "\"" {
        inQuotes = true
        hadQuotes = true
      } else if c == " " || c == "\t" {
        if !current.isEmpty || hadQuotes { tokens.append(Token(current, quoted: hadQuotes)) }
        current = ""
        hadQuotes = false
      } else {
        current.append(c)
      }
    }
    if inQuotes { throw InspectError("unterminated quote") }
    if !current.isEmpty || hadQuotes { tokens.append(Token(current, quoted: hadQuotes)) }
    return tokens
  }

  /// The word as it was written, quoted again when it was.
  public var written: String { quoted ? "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" : text }
}

public struct InspectError: Error, Sendable, CustomStringConvertible {
  public var message: String
  public init(_ message: String) { self.message = message }
  public var description: String { message }
}

/// A length along one axis: a fraction of the extent it's measured in, points, or the source's pixels.
public enum Length: Sendable, Equatable {
  case fraction(Double)
  case points(Double)
  case pixels(Double)

  /// `0.25`, `25%`, `120pt`, `240px`, and a bare number beyond 1 is points (`120`); negative values only when
  /// `signed`.
  public init(parsing text: String, signed: Bool = false) throws(InspectError) {
    var t = Substring(text.lowercased())
    var unit = ""
    for suffix in ["pt", "px", "%"] where t.hasSuffix(suffix) {
      unit = suffix
      t = t.dropLast(suffix.count)
      break
    }
    guard let v = Double(t), v.isFinite else { throw InspectError("bad length \(text)") }
    if !signed, v < 0 { throw InspectError("negative length \(text)") }
    switch unit {
    case "pt": self = .points(v)
    case "px": self = .pixels(v)
    case "%": self = .fraction(v / 100)
    default:
      // Up to 1 a fraction, beyond it points (`right-20`, `200x80`).
      self = abs(v) > 1 ? .points(v) : .fraction(v)
    }
  }

  /// In points, for an extent of `extent` points and `scale` pixels per point.
  public func points(extent: Double, scale: Double) -> Double {
    switch self {
    case .fraction(let f): f * extent
    case .points(let p): p
    case .pixels(let p): p / max(scale, 0.001)
    }
  }
}

/// Where along an axis: an edge (or the centre) plus an offset. `0.5`, `120pt` and `25%` count from the left or top;
/// `right-24pt`, `bottom-20pt`, `center+40pt` from that edge.
public struct Axis: Sendable, Equatable {
  public enum Edge: Sendable, Equatable {
    case start, center, end
  }
  public var edge: Edge
  public var offset: Length

  public init(edge: Edge, offset: Length) {
    self.edge = edge
    self.offset = offset
  }

  public init(parsing text: String, horizontal: Bool) throws(InspectError) {
    let lower = text.lowercased()
    let edges: [(String, Edge)] =
      horizontal
      ? [("left", .start), ("right", .end), ("center", .center), ("centre", .center)]
      : [("top", .start), ("bottom", .end), ("center", .center), ("centre", .center)]
    for (word, edge) in edges where lower.hasPrefix(word) {
      let rest = String(lower.dropFirst(word.count))
      self.edge = edge
      if rest.isEmpty {
        offset = .points(0)
      } else {
        guard rest.hasPrefix("+") || rest.hasPrefix("-") else { throw InspectError("bad position \(text)") }
        offset = try Length(parsing: rest, signed: true)
      }
      return
    }
    for word in horizontal ? ["top", "bottom"] : ["left", "right"] where lower.hasPrefix(word) {
      throw InspectError("\(word) in a \(horizontal ? "horizontal" : "vertical") position: \(text)")
    }
    edge = .start
    offset = try Length(parsing: text)
  }

  public static func isAxis(_ text: String, horizontal: Bool) -> Bool {
    (try? Axis(parsing: text, horizontal: horizontal)) != nil
  }

  /// A position in points within `start ..< start + extent`.
  public func resolve(start: Double, extent: Double, scale: Double) -> Double {
    let base =
      switch edge {
      case .start: start
      case .center: start + extent / 2
      case .end: start + extent
      }
    return base + offset.points(extent: extent, scale: scale)
  }
}

/// The content a position is measured in: its size in points, pixels per point, and its elements when known.
public struct Space: Sendable {
  public var width: Double
  public var height: Double
  public var scale: Double
  public var elements: [UIElement]?

  public init(width: Double, height: Double, scale: Double, elements: [UIElement]? = nil) {
    self.width = width
    self.height = height
    self.scale = scale
    self.elements = elements
  }

  /// The element a reference names: `@3` (its number in `elements`), or a label, matched whole first, then as a
  /// prefix, then anywhere, ignoring case; interactive elements win a tie.
  public func element(_ reference: String) throws(InspectError) -> UIElement {
    guard let elements else { throw InspectError("this host doesn't list elements for the shared content") }
    if reference.hasPrefix("@"), let n = Int(reference.dropFirst()) {
      guard elements.indices.contains(n) else { throw InspectError("no element @\(n) (there are \(elements.count))") }
      return elements[n]
    }
    let wanted = reference.lowercased()
    let visible = elements.filter { $0.width > 0 && $0.height > 0 }
    for match in [
      { (e: UIElement) in e.label.lowercased() == wanted }, { $0.label.lowercased().hasPrefix(wanted) },
      { $0.label.lowercased().contains(wanted) || $0.value.lowercased().contains(wanted) },
    ] {
      let found = visible.filter(match)
      if let best = found.first(where: { UIElement.interactiveRoles.contains($0.role) }) ?? found.first { return best }
    }
    throw InspectError("no element \"\(reference)\"")
  }
}

extension UIElement {
  static let interactiveRoles: Set<String> = [
    "button", "checkbox", "radio", "link", "textfield", "menuitem", "popup", "tab", "slider", "switch", "combobox",
    "menubutton", "segment", "toggle", "cell", "securefield", "searchfield", "datepicker", "colorwell", "menu",
  ]
}

/// A point to click or move to.
public enum PointSpec: Sendable, Equatable {
  case axes(Axis, Axis)
  /// An element's centre, or a position measured in its frame (`"Name" right+20pt`).
  case element(String, Axis?, Axis?)

  /// Reads a point from `tokens` at `i` (moving it past): `x y`, or an element (`"Save"`, `@3`) with optional axes.
  public static func parse(_ tokens: [Token], _ i: inout Int) throws(InspectError) -> PointSpec {
    guard i < tokens.count else { throw InspectError("expected a point (x y, or an element in quotes)") }
    let first = tokens[i]
    if first.quoted || first.text.hasPrefix("@") {
      i += 1
      var x: Axis?
      var y: Axis?
      if i < tokens.count, !tokens[i].quoted, Axis.isAxis(tokens[i].text, horizontal: true),
        tokens[i].text.first.map({ $0.isLetter }) == true
      {
        x = try Axis(parsing: tokens[i].text, horizontal: true)
        i += 1
        if i < tokens.count, !tokens[i].quoted, tokens[i].text.first.map({ $0.isLetter }) == true,
          Axis.isAxis(tokens[i].text, horizontal: false)
        {
          y = try Axis(parsing: tokens[i].text, horizontal: false)
          i += 1
        }
      }
      return .element(first.text, x, y)
    }
    guard i + 1 < tokens.count else { throw InspectError("expected x y, got \(first.text) alone") }
    let x = try Axis(parsing: tokens[i].text, horizontal: true)
    let y = try Axis(parsing: tokens[i + 1].text, horizontal: false)
    i += 2
    return .axes(x, y)
  }

  /// The point in points from the content's top-left corner, and how it was found.
  public func resolve(in space: Space) throws(InspectError) -> (x: Double, y: Double, note: String?) {
    switch self {
    case .axes(let x, let y):
      return (
        x.resolve(start: 0, extent: space.width, scale: space.scale),
        y.resolve(start: 0, extent: space.height, scale: space.scale), nil
      )
    case .element(let reference, let x, let y):
      let e = try space.element(reference)
      let px = (x ?? Axis(edge: .center, offset: .points(0))).resolve(start: e.x, extent: e.width, scale: space.scale)
      let py = (y ?? Axis(edge: .center, offset: .points(0))).resolve(start: e.y, extent: e.height, scale: space.scale)
      return (px, py, "\(e.role) \(quotedLabel(e.label))")
    }
  }
}

func quotedLabel(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\"", with: "\\\"") + "\"" }

/// The corners and edge middles a corner box hangs from.
public enum Anchor: String, Sendable, CaseIterable {
  case tl, t, tr, l, c, r, bl, b, br

  var edges: (Axis.Edge, Axis.Edge) {
    switch self {
    case .tl: (.start, .start)
    case .t: (.center, .start)
    case .tr: (.end, .start)
    case .l: (.start, .center)
    case .c: (.center, .center)
    case .r: (.end, .center)
    case .bl: (.start, .end)
    case .b: (.center, .end)
    case .br: (.end, .end)
    }
  }
}

/// A part of the content: everything, the part that changes (`auto`, captures only), a box, a box in a corner, or
/// an element's frame.
public enum AreaSpec: Sendable, Equatable {
  case full
  case auto
  case box(Axis, Axis, Length, Length)
  case corner(Anchor, Length, Length, inset: Length)
  case element(String, pad: Length)

  /// Reads an area at `i`: `full`, `auto`, `x y w h`, `br 140x48pt [inset 12pt]`, `of "Save" [pad 8pt]`.
  public static func parse(_ tokens: [Token], _ i: inout Int) throws(InspectError) -> AreaSpec {
    guard i < tokens.count else { throw InspectError("expected an area") }
    let word = tokens[i].text.lowercased()
    // `"Card"`, `@3`: as `of "Card"`.
    if tokens[i].quoted || word.hasPrefix("@") {
      let reference = tokens[i].text
      i += 1
      var pad = Length.points(0)
      if i + 1 < tokens.count, tokens[i].text.lowercased() == "pad" {
        pad = try Length(parsing: tokens[i + 1].text)
        i += 2
      }
      return .element(reference, pad: pad)
    }
    if !tokens[i].quoted {
      if word == "full" {
        i += 1
        return .full
      }
      if word == "auto" {
        i += 1
        return .auto
      }
      if word == "of" {
        guard i + 1 < tokens.count else { throw InspectError("of needs an element") }
        let reference = tokens[i + 1].text
        i += 2
        var pad = Length.points(0)
        if i + 1 < tokens.count, tokens[i].text.lowercased() == "pad" {
          pad = try Length(parsing: tokens[i + 1].text)
          i += 2
        }
        return .element(reference, pad: pad)
      }
      if let anchor = Anchor(rawValue: word), i + 1 < tokens.count {
        let (w, h) = try Self.size(tokens[i + 1].text)
        i += 2
        var inset = Length.points(0)
        if i + 1 < tokens.count, tokens[i].text.lowercased() == "inset" {
          inset = try Length(parsing: tokens[i + 1].text)
          i += 2
        }
        return .corner(anchor, w, h, inset: inset)
      }
    }
    guard i + 3 < tokens.count else { throw InspectError("expected x y w h") }
    let x = try Axis(parsing: tokens[i].text, horizontal: true)
    let y = try Axis(parsing: tokens[i + 1].text, horizontal: false)
    let w = try Length(parsing: tokens[i + 2].text)
    let h = try Length(parsing: tokens[i + 3].text)
    i += 4
    return .box(x, y, w, h)
  }

  /// `140x48pt` (the unit applies to both), `140ptx48pt`, `0.2x0.1`.
  static func size(_ text: String) throws(InspectError) -> (Length, Length) {
    let lower = text.lowercased()
    var unit = ""
    for suffix in ["pt", "px", "%"] where lower.hasSuffix(suffix) {
      unit = suffix
      break
    }
    let parts = lower.split(separator: "x", maxSplits: 1).map(String.init)
    guard parts.count == 2 else { throw InspectError("bad size \(text) (write WxH, like 140x48pt)") }
    var a = parts[0]
    if !unit.isEmpty, !a.hasSuffix("pt"), !a.hasSuffix("px"), !a.hasSuffix("%") { a += unit }
    return (try Length(parsing: a), try Length(parsing: parts[1]))
  }

  /// The area in points (x, y, width, height), clipped to the content; nil for `auto`.
  public func resolve(in space: Space) throws(InspectError) -> (rect: PointRect, note: String?)? {
    let s = space.scale
    var note: String?
    let rect: PointRect
    switch self {
    case .full:
      rect = PointRect(x: 0, y: 0, width: space.width, height: space.height)
    case .auto:
      return nil
    case .box(let x, let y, let w, let h):
      rect = PointRect(
        x: x.resolve(start: 0, extent: space.width, scale: s), y: y.resolve(start: 0, extent: space.height, scale: s),
        width: w.points(extent: space.width, scale: s), height: h.points(extent: space.height, scale: s))
    case .corner(let anchor, let w, let h, let inset):
      let width = w.points(extent: space.width, scale: s)
      let height = h.points(extent: space.height, scale: s)
      let ix = inset.points(extent: space.width, scale: s)
      let iy = inset.points(extent: space.height, scale: s)
      let (ex, ey) = anchor.edges
      let x: Double =
        switch ex {
        case .start: ix
        case .center: (space.width - width) / 2
        case .end: space.width - width - ix
        }
      let y: Double =
        switch ey {
        case .start: iy
        case .center: (space.height - height) / 2
        case .end: space.height - height - iy
        }
      rect = PointRect(x: x, y: y, width: width, height: height)
    case .element(let reference, let pad):
      let e = try space.element(reference)
      let p = pad.points(extent: max(e.width, e.height), scale: s)
      rect = PointRect(x: e.x - p, y: e.y - p, width: e.width + 2 * p, height: e.height + 2 * p)
      note = "\(e.role) \(quotedLabel(e.label))"
    }
    let clipped = rect.clipped(width: space.width, height: space.height)
    guard clipped.width > 0, clipped.height > 0 else {
      throw InspectError("the area \(rect) is outside the \(Int(space.width))x\(Int(space.height)) pt content")
    }
    return (clipped, note)
  }
}

/// A rectangle in points.
public struct PointRect: Sendable, Equatable, CustomStringConvertible, Codable {
  public var x: Double
  public var y: Double
  public var width: Double
  public var height: Double
  public init(x: Double, y: Double, width: Double, height: Double) {
    self.x = x
    self.y = y
    self.width = width
    self.height = height
  }
  public func clipped(width w: Double, height h: Double) -> PointRect {
    let x0 = min(max(x, 0), w)
    let y0 = min(max(y, 0), h)
    let x1 = min(max(x + width, x0), w)
    let y1 = min(max(y + height, y0), h)
    return PointRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
  }
  /// In pixels at `scale`, rounded outward.
  public func pixels(scale: Double) -> Rect {
    let x0 = Int((x * scale).rounded(.down))
    let y0 = Int((y * scale).rounded(.down))
    let x1 = Int(((x + width) * scale).rounded(.up))
    let y1 = Int(((y + height) * scale).rounded(.up))
    return Rect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
  }
  public var description: String { "\(fmtPt(x)),\(fmtPt(y)) \(fmtPt(width))x\(fmtPt(height)) pt" }
}

func fmtPt(_ v: Double) -> String {
  v == v.rounded() ? String(Int(v)) : String(format: "%.1f", v)
}

/// A moment: an offset after the last input the host posted, or after a mark.
public struct TimeSpec: Sendable, Equatable {
  public var mark: String?
  /// Microseconds.
  public var offset: Int64

  public init(mark: String? = nil, offset: Int64) {
    self.mark = mark
    self.offset = offset
  }

  /// `+250ms`, `250ms`, `1.5s`, `mark:open`, `mark:open+100ms`.
  public init(parsing text: String) throws(InspectError) {
    var rest = Substring(text)
    if rest.hasPrefix("mark:") {
      rest = rest.dropFirst(5)
      let end = rest.firstIndex(where: { $0 == "+" || $0 == "-" }) ?? rest.endIndex
      let name = String(rest[..<end])
      guard !name.isEmpty else { throw InspectError("mark: needs a name") }
      mark = name
      rest = rest[end...]
    }
    if rest.isEmpty {
      offset = 0
    } else {
      let negative = rest.hasPrefix("-")
      if rest.hasPrefix("+") || rest.hasPrefix("-") { rest = rest.dropFirst() }
      let us = try Duration(parsing: String(rest)).microseconds
      offset = negative ? -Int64(us) : Int64(us)
    }
  }
}

/// A span of time: `600ms`, `1.5s`, or a bare number of milliseconds.
public struct Duration: Sendable, Equatable {
  public var microseconds: UInt64
  public init(microseconds: UInt64) { self.microseconds = microseconds }
  public init(ms: Double) { microseconds = UInt64(max(ms, 0) * 1000) }

  public init(parsing text: String) throws(InspectError) {
    let lower = text.lowercased()
    var factor = 1000.0
    var number = Substring(lower)
    if lower.hasSuffix("ms") {
      number = number.dropLast(2)
    } else if lower.hasSuffix("s") {
      number = number.dropLast()
      factor = 1_000_000
    }
    guard let v = Double(number), v.isFinite, v >= 0 else { throw InspectError("bad duration \(text)") }
    microseconds = UInt64(v * factor)
  }

  public static func isDuration(_ text: String) -> Bool {
    let lower = text.lowercased()
    return (lower.hasSuffix("ms") || lower.hasSuffix("s")) && (try? Duration(parsing: text)) != nil
  }

  public var ms: Double { Double(microseconds) / 1000 }
}
