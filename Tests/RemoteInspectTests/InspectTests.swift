import Foundation
import RemoteCore
import Testing
@testable import RemoteInspect

/// A plain screen: a light background, a title and a blue button, drawn at `scale` pixels per point.
func screen(width: Int = 400, height: Int = 300, button: Rect = Rect(x: 280, y: 240, width: 100, height: 40), color: Color = Color(hex: 0x0A84FF)) -> Bitmap {
  var b = Bitmap(width: width, height: height, fill: Color(hex: 0xF2F2F7))
  b.text("Title", at: 20, 20, Color(hex: 0x1C1C1E), scale: 3)
  b.fill(button, color)
  b.text("Save", at: button.x + 20, button.y + 12, .white, scale: 2)
  return b
}

func point(_ text: String, _ space: Space) throws -> (Double, Double) {
  var i = 0
  let p = try PointSpec.parse(try Token.split(text), &i).resolve(in: space)
  return (p.x, p.y)
}

func area(_ text: String, _ space: Space) throws -> PointRect? {
  var i = 0
  return try AreaSpec.parse(try Token.split(text), &i).resolve(in: space)?.rect
}

@Suite struct CoordinateTests {
  let space = Space(
    width: 800, height: 600, scale: 2,
    elements: [
      UIElement(role: "button", label: "Save", value: "", x: 680, y: 540, width: 100, height: 40),
      UIElement(role: "text", label: "Saved 2 min ago", value: "", x: 20, y: 20, width: 200, height: 20),
    ])

  @Test func pointsFollowEdges() throws {
    #expect(try point("0.5 0.5", space) == (400, 300))
    #expect(try point("25% 120", space) == (200, 120))
    #expect(try point("right-20 bottom-20", space) == (780, 580))
    #expect(try point("right-20pt bottom-10%", space) == (780, 540))
    #expect(try point("center+40 center", space) == (440, 300))
    #expect(try point("400px 100px", space) == (200, 50))
  }

  @Test func pointsOnElements() throws {
    #expect(try point("\"Save\"", space) == (730, 560))
    #expect(try point("@1", space) == (120, 30))
    #expect(try point("\"saved\"", space) == (120, 30))
    #expect(try point("\"Save\" left+10 top+5", space) == (690, 545))
    #expect(throws: InspectError.self) { try point("\"Nowhere\"", space) }
  }

  @Test func areasFollowCorners() throws {
    #expect(try area("br 200x80", space) == PointRect(x: 600, y: 520, width: 200, height: 80))
    #expect(try area("br 200x80 inset 8", space) == PointRect(x: 592, y: 512, width: 200, height: 80))
    #expect(try area("tl 50%x0.5", space) == PointRect(x: 0, y: 0, width: 400, height: 300))
    #expect(try area("\"Save\" pad 10", space) == PointRect(x: 670, y: 530, width: 120, height: 60))
    #expect(try area("10 20 100 50", space) == PointRect(x: 10, y: 20, width: 100, height: 50))
    #expect(try area("auto", space) == nil)
  }

  @Test func jobsParse() throws {
    guard case .capture(let c) = try Job.parse("capture fps 60 for 500ms region auto audio then click \"Save\"") else {
      Issue.record("not a capture")
      return
    }
    #expect(c.fps == 60 && c.duration == Duration(ms: 500) && c.area == .auto && c.audio)
    #expect(c.trigger != nil)
    #expect(throws: InspectError.self) { try Job.parse("capture fps 30") }
    #expect(throws: InspectError.self) { try Job.parse("shot region auto") }
    guard case .waitFor(let label, let gone, let max) = try Job.parse("waitfor gone \"Spinner\" max 2s") else {
      Issue.record("not a waitfor")
      return
    }
    #expect(label == "Spinner" && gone && max == Duration(ms: 2000))
    guard case .input(.key(let chord)) = try Job.parse("key cmd+shift+z") else {
      Issue.record("not a key")
      return
    }
    #expect(chord.usage == 0x1D && chord.modifiers.map(\.name) == ["cmd", "shift"])
  }

  /// Pointer commands end with the modifier keys they hold: `click "Folder" option`, `drag 0.1 0.1 to 0.5 0.5 cmd+shift`.
  @Test func pointerCommandsTakeModifiers() throws {
    guard case .input(.click(.left, 1, .element("Folder", nil, nil), let held)) = try Job.parse("click \"Folder\" option")
    else {
      Issue.record("not a click on an element")
      return
    }
    #expect(held.map(\.flag) == [.option] && held.map(\.usage) == [0xE2])
    guard case .input(.click(.left, 1, .element("@3", _, _), let edges)) = try Job.parse("click @3 left+8 alt ctrl")
    else {
      Issue.record("not a click with an edge")
      return
    }
    #expect(edges.map(\.flag) == [.option, .control])
    guard case .input(.click(.right, 1, .axes, let cmd)) = try Job.parse("rightclick right-20 bottom-20 cmd") else {
      Issue.record("not a right click")
      return
    }
    #expect(cmd.map(\.name) == ["cmd"])
    guard case .input(.click(.left, 2, _, let doubled)) = try Job.parse("doubleclick 0.5 0.5 shift shift") else {
      Issue.record("not a double click")
      return
    }
    #expect(doubled.map(\.flag) == [.shift])
    guard case .input(.drag(_, _, let dragged)) = try Job.parse("drag 0.1 0.1 to 0.5 0.5 cmd+shift") else {
      Issue.record("not a drag")
      return
    }
    #expect(dragged.map(\.flag) == [.command, .shift])
    guard case .input(.move(_, let moved)) = try Job.parse("move \"Row\" option") else {
      Issue.record("not a move")
      return
    }
    #expect(moved.map(\.flag) == [.option])
    guard case .input(let plain) = try Job.parse("click \"Save\"") else {
      Issue.record("not a click")
      return
    }
    #expect(plain.heldModifiers.isEmpty)
    #expect(throws: InspectError.self) { try Job.parse("click \"Save\" a") }
    #expect(throws: InspectError.self) { try Job.parse("click \"Save\" option \"Other\"") }
    #expect(throws: InspectError.self) { try Job.parse("click 0.5 0.5 return") }
  }
}

@Suite struct PictureTests {
  @Test func pngRoundTrips() throws {
    let picture = screen()
    #expect(PNG.decode(PNG.encode(picture)) == picture)
    #expect(PNG.decode(PNG.encodePortable(picture)) == picture)
  }

  @Test func sheetsStayWithinTheImageLimits() {
    for count in [1, 4, 30, 120] {
      let cells = (0..<count).map { Sheet.Cell(picture: Bitmap(width: 640, height: 400), label: "+\($0) ms") }
      let (pages, _) = Sheet.pages(cells, title: "capture", preferred: 1, minimum: 0.2)
      for page in pages {
        #expect(max(page.width, page.height) <= Sheet.maxSide)
        #expect(page.width * page.height <= Sheet.maxArea * 11 / 10)
      }
    }
  }
}

@Suite struct CompareTests {
  func compare(_ a: Bitmap, _ b: Bitmap) -> Compare.Result {
    Compare.stills(Compare.Side(picture: a, snapshot: nil, name: "a"), Compare.Side(picture: b, snapshot: nil, name: "b"))
  }

  @Test func sameIsUnchanged() {
    let r = compare(screen(), screen())
    #expect(!r.changed && r.regions.isEmpty)
  }

  @Test func aSmallMoveIsAMove() {
    let r = compare(screen(), screen(button: Rect(x: 284, y: 240, width: 100, height: 40)))
    #expect(r.regions.count == 1)
    #expect(r.regions.first?.verdict == "moved 4 px right")
  }

  @Test func aFarMoveIsOneMove() {
    let r = compare(screen(), screen(button: Rect(x: 20, y: 240, width: 100, height: 40)))
    #expect(r.regions.count == 1)
    #expect(r.regions.first?.verdict == "moved 260 px left")
  }

  @Test func aResizeAndAColourChange() {
    let wider = compare(screen(), screen(button: Rect(x: 280, y: 240, width: 110, height: 40)))
    #expect(wider.regions.first?.verdict.contains("10 px wider") == true)
    let recoloured = compare(screen(), screen(color: Color(hex: 0x0060DF)))
    #expect(recoloured.regions.first?.verdict.hasPrefix("colour #0A84FF -> #0060DF") == true)
  }

  @Test func aScrollMovesEverything() {
    var a = Bitmap(width: 300, height: 400, fill: .white)
    for y in stride(from: 10, to: 400, by: 37) { a.fill(Rect(x: 10, y: y, width: 200 + y % 60, height: 12), Color(hex: 0x333333)) }
    let b = a.cropped(Rect(x: 0, y: 6, width: 300, height: 394))
    var shifted = Bitmap(width: 300, height: 400, fill: .white)
    shifted.draw(b, at: 0, 0)
    let r = compare(a, shifted)
    #expect(r.lines.contains { $0.hasPrefix("everything moved 6 px up") })
  }

  @Test func elementsAreDiffed() {
    let a = [UIElement(role: "button", label: "Save", value: "", x: 10, y: 10, width: 80, height: 30),
             UIElement(role: "text", label: "Clicks: 0", value: "", x: 10, y: 50, width: 80, height: 20)]
    let b = [UIElement(role: "button", label: "Save", value: "", x: 14, y: 10, width: 80, height: 30),
             UIElement(role: "text", label: "Clicks: 1", value: "", x: 10, y: 50, width: 80, height: 20),
             UIElement(role: "button", label: "Undo", value: "", x: 100, y: 10, width: 60, height: 30)]
    let diff = Compare.elementDiff(a, b)
    #expect(diff.contains("button \"Save\": moved 10,10 -> 14,10"))
    #expect(diff.contains("text \"Clicks: 0\" -> \"Clicks: 1\""))
    #expect(diff.contains { $0.hasPrefix("added button \"Undo\"") })
  }

  @Test func measureFindsPadding() {
    let picture = screen()
    let snapshot = Snapshot(
      width: 400, height: 300, scale: 1, region: PointRect(x: 0, y: 0, width: 400, height: 300),
      elements: [UIElement(role: "button", label: "Save", value: "", x: 280, y: 240, width: 100, height: 40)])
    let lines = Measure.run(picture: picture, snapshot: snapshot)
    #expect(lines.contains { $0.contains("background #0A84FF") && $0.contains("padding l 20") && $0.contains("t 12") })
  }
}

@Suite struct AudioTests {
  /// Silence with a 1 kHz beep at 50 ms and a 440 Hz tone at 300 ms.
  func clip() -> AudioClip {
    let rate = 48_000.0
    var samples = [Float](repeating: 0, count: Int(rate * 0.6))
    for (start, hz, length) in [(0.05, 1000.0, 0.06), (0.3, 440.0, 0.12)] {
      for i in 0..<Int(length * rate) {
        let t = Double(i) / rate
        samples[Int(start * rate) + i] = Float(0.5 * min(1, t / 0.003) * sin(2 * .pi * hz * t))
      }
    }
    return AudioClip(samples: samples, channels: 1, sampleRate: rate, start: 1_000_000)
  }

  @Test func onsetsAndPitch() {
    let analysis = AudioAnalysis(clip: clip(), t0: 1_000_000)
    #expect(analysis.onsets.count == 2)
    #expect(abs(Double(analysis.onsets[0].time) - 50_000) < 2_000)
    #expect(abs(Double(analysis.onsets[1].time) - 300_000) < 2_000)
    #expect(abs(analysis.onsets[0].frequency - 1000) < 25)
    #expect(abs(analysis.onsets[1].frequency - 440) < 25)
    #expect(analysis.clipped == 0)
  }

  /// A loopback delivers nothing until something plays: the first chunk starts with the beep.
  @Test func aSoundAtTheFirstSampleCountsWithPadding() {
    let whole = clip()
    let fromBeep = Array(whole.samples[Int(0.05 * 48_000)...])
    let chunk = AudioChunk(samples: fromBeep, channels: 1, sampleRate: 48_000, time: 1_050_000)
    let padded = AudioClip(chunks: [chunk], from: 1_000_000, through: 1_600_000)!
    #expect(padded.start == 1_000_000)
    let analysis = AudioAnalysis(clip: padded, t0: 1_000_000)
    #expect(analysis.onsets.count == 2)
    #expect(abs(Double(analysis.onsets.first?.time ?? 0) - 50_000) < 2_000)
  }

  @Test func wavHasItsHeader() {
    let wav = clip().wav()
    #expect(wav.prefix(4) == Data("RIFF".utf8))
    #expect(wav.count == 44 + 28_800 * 2)
  }
}

@Test func punctuationKeysByCharacterOrName() throws {
  #expect(try KeyName.chord([",", "cmd"]).usage == 0x36)
  #expect(try KeyName.chord(["comma", "cmd"]).modifiers.map(\.name) == ["cmd"])
  #expect(try KeyName.usage("/") == 0x38)
  #expect(try KeyName.usage("backslash") == 0x31)
}
