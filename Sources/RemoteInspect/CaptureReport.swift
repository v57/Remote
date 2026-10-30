import Foundation
import RemoteCore

/// A finished capture turned into what an agent reads: frame sheets, an audio timeline, and lines of facts.
public struct CaptureReport {
  public var lines: [String] = []
  public var parts: [(name: String, data: Data)] = []

  /// What the capture recorded, for the report.
  public struct Input {
    public var store: FrameStore
    /// When the trigger took effect (t = 0) and when the capture ended, on `Clock`.
    public var t0: UInt64
    public var end: UInt64
    public var options: Job.Capture
    /// Pixels per point of the frames.
    public var scale: Double
    /// The area in pixels (nil: `auto`), resolved against the content; a note on how (an element's name).
    public var area: Rect?
    public var areaNote: String?
    /// Resolves the area again for a frame of another size (`follow`).
    public var areaForSize: ((Size) -> Rect?)?
    public var trigger: String?
    public var audio: AudioClip?
    public var audioSource: String?
    public var outputLatency: (device: String, ms: Double)?

    public init(store: FrameStore, t0: UInt64, end: UInt64, options: Job.Capture, scale: Double) {
      self.store = store
      self.t0 = t0
      self.end = end
      self.options = options
      self.scale = scale
    }
  }

  /// One frame on the sheet: which stored frame, the time it stands for (from t0, µs), and how many ticks showed it.
  struct Sample {
    var index: Int
    var time: Int64
    var repeats: Int
    var lastTime: Int64
    var isBefore: Bool
  }

  public static func make(_ input: Input) -> CaptureReport {
    var report = CaptureReport()
    let store = input.store
    let options = input.options
    let times = store.times
    guard !times.isEmpty else {
      report.lines.append("failed: no frames arrived")
      return report
    }
    let t0 = input.t0
    func rel(_ t: UInt64) -> Int64 { Int64(t) - Int64(t0) }
    let beforeIndex = times.lastIndex(where: { $0 < t0 }) ?? 0
    let lastIndex = times.count - 1

    // The area: given, or the box around every change.
    let full = Rect(x: 0, y: 0, width: store.width, height: store.height)
    var area = input.area ?? full
    var autoNote: String?
    if input.area == nil {
      var changed = Rect(x: 0, y: 0, width: 0, height: 0)
      for i in 0...lastIndex { changed = changed.union(store.changed(i)) }
      if changed.isEmpty {
        autoNote = "nothing changed, so the whole picture"
      } else {
        let pad = Int(8 * input.scale)
        area = Rect(x: changed.x - pad, y: changed.y - pad, width: changed.width + 2 * pad, height: changed.height + 2 * pad)
          .clamped(width: store.width, height: store.height)
      }
    }

    // Samples: each tick of the frame rate, or each distinct frame.
    var samples: [Sample] = [Sample(index: beforeIndex, time: rel(times[beforeIndex]), repeats: 1, lastTime: 0, isBefore: true)]
    let interval = 1_000_000 / Double(max(options.fps, 1))
    let span = Int64(input.end) - Int64(t0)
    if options.changesOnly {
      for i in (beforeIndex + 1)..<times.count where times[i] >= t0 || i > beforeIndex {
        samples.append(Sample(index: i, time: rel(times[i]), repeats: 1, lastTime: rel(times[i]), isBefore: false))
      }
    } else {
      var k = 0.0
      while Int64(k * interval) <= span {
        let tick = Int64(t0) + Int64(k * interval)
        let index = store.index(at: UInt64(max(tick, 0)))
        samples.append(Sample(index: index, time: Int64(k * interval), repeats: 1, lastTime: Int64(k * interval), isBefore: false))
        k += 1
      }
    }
    // Runs of the same frame show once.
    var merged: [Sample] = []
    for s in samples {
      if let last = merged.last, last.index == s.index || store.same(last.index, s.index, in: area) {
        merged[merged.count - 1].repeats += 1
        merged[merged.count - 1].lastTime = s.time
      } else {
        merged.append(s)
      }
    }

    var summaryMotion: CaptureSummary.MotionSummary?
    var summarySounds: [CaptureSummary.Sound] = []
    var summaryGaps: [Double] = []
    // Facts.
    let firstChange = (beforeIndex + 1..<times.count).first { !store.same(beforeIndex, $0, in: area) }
    var settled: Int?
    var stillMoving = false
    if let firstChange {
      // The last frame that differs from the one before it.
      var last = firstChange
      for i in (firstChange + 1)..<max(times.count, firstChange + 1) where !store.same(i - 1, i, in: area) { last = i }
      settled = last
      stillMoving = Int64(input.end) - Int64(times[last]) < 100_000 && rel(times[last]) > 0
    }
    let changedShare: Double = {
      let a = store.bitmap(beforeIndex, rect: area)
      let b = store.bitmap(lastIndex, rect: area)
      guard a.width == b.width, a.height == b.height, a.width * a.height > 0 else { return 1 }
      var n = 0
      for i in stride(from: 0, to: a.pixels.count, by: 4)
      where a.pixels[i] != b.pixels[i] || a.pixels[i + 1] != b.pixels[i + 1] || a.pixels[i + 2] != b.pixels[i + 2] {
        n += 1
      }
      return Double(n) / Double(a.width * a.height)
    }()

    // The sheet.
    var cells: [Sheet.Cell] = []
    for s in merged {
      var picture = store.bitmap(s.index, rect: area)
      if input.options.follow, let resolve = input.areaForSize {
        let frame = store.bitmap(s.index)
        if let r = resolve(frame.size) { picture = frame.cropped(r) }
      }
      let label: String
      if s.isBefore {
        label = s.repeats > 1 ? "before to \(ms(s.lastTime)) ms" : "before"
      } else if s.repeats > 1 {
        label = "\(ms(s.time))-\(ms(s.lastTime, sign: false)) ms (x\(s.repeats))"
      } else {
        label = "\(ms(s.time)) ms"
      }
      let highlight = firstChange.map { s.index == $0 && !s.isBefore } ?? false
      cells.append(Sheet.Cell(picture: picture, label: label, highlight: highlight))
    }
    let what = options.changesOnly ? "every change" : "\(options.fps) fps"
    let title = "capture \(what), 0-\(ms(span, sign: false)) ms\(input.trigger.map { ", after " + $0 } ?? "")"
    let preferred = options.scale ?? 1
    // Down to 0.4 of a point per pixel, so a whole window's frames share a page.
    var minimum = 0.4 / max(input.scale, 1)
    if let maxSide = options.maxSide { minimum = min(minimum, Double(maxSide) / Double(max(area.width, area.height))) }
    let (pages, layout) = Sheet.pages(
      cells, title: title, preferred: min(preferred, options.maxSide.map { Double($0) / Double(max(area.width, area.height)) } ?? preferred),
      minimum: minimum)
    for (n, page) in pages.enumerated() { report.parts.append((n == 0 ? "sheet.png" : "sheet-\(n + 1).png", PNG.encode(page))) }

    report.lines.append(
      "ok capture \(merged.count) frames 0-\(ms(span, sign: false)) ms at \(what), region \(area.width)x\(area.height) px"
        + " (\(PointRect(x: Double(area.x) / input.scale, y: Double(area.y) / input.scale, width: Double(area.width) / input.scale, height: Double(area.height) / input.scale)))"
        + "\(input.areaNote.map { " of " + $0 } ?? "")\(autoNote.map { ", " + $0 } ?? ""), \(pages.count) page\(pages.count == 1 ? "" : "s")"
        + (layout.scale < 0.999 ? ", frames at \(String(format: "%.2f", layout.scale))x" : ""))
    if let firstChange {
      var line = "first change \(ms(rel(times[firstChange]))) ms"
      if let settled {
        line += stillMoving ? ", still changing at the end" : ", settled \(ms(rel(times[settled]))) ms"
      }
      line += ", \(Int((changedShare * 100).rounded()))% of the region changed"
      report.lines.append(line)
      // Gaps between changes while it moved: hitches show as long ones.
      if let settled, settled > firstChange {
        let gaps = (firstChange + 1...settled).map { Double(times[$0] - times[$0 - 1]) / 1000 }
        summaryGaps = gaps
        report.lines.append("frame gaps: " + gapSummary(gaps, starts: (firstChange + 1...settled).map { rel(times[$0]) }))
      }
      let through = settled ?? lastIndex
      let moving = store.movingPart(from: beforeIndex + 1, through: through, in: area) ?? area
      if let motion = Motion.analyze(store: store, area: moving, from: beforeIndex, through: through, t0: t0, scale: input.scale) {
        var line = motion.line
        summaryMotion = CaptureSummary.MotionSummary(motion, area: moving, scale: input.scale)
        if moving != area {
          let s = input.scale
          line += " (the part at \(PointRect(x: Double(moving.x) / s, y: Double(moving.y) / s, width: Double(moving.width) / s, height: Double(moving.height) / s)))"
        }
        report.lines.append(line)
      }
    } else {
      report.lines.append("nothing changed in the region during the capture")
    }
    if let at = store.overBudgetAt {
      report.lines.append("memory cap reached at \(ms(rel(at))) ms: later frames dropped (capture a smaller region)")
    }
    if options.frames {
      for (n, s) in merged.enumerated() {
        report.parts.append(("frame-\(n).png", PNG.encode(store.bitmap(s.index, rect: area))))
      }
    }

    // Sound.
    if options.audio {
      if let clip = input.audio, clip.frameCount > 0 {
        let analysis = AudioAnalysis(clip: clip, t0: t0)
        summarySounds = analysis.onsets.map { .init(time: Double($0.time) / 1000, hz: $0.frequency, db: $0.peakDB) }
        let visual = VisualEvents(
          firstChange: firstChange.map { rel(times[$0]) }, settled: settled.map { rel(times[$0]) },
          starts: Self.motionStarts(store: store, area: area, from: beforeIndex + 1, t0: t0))
        report.lines += analysis.lines(source: input.audioSource, visual: visual, frameInterval: interval)
        if let latency = input.outputLatency {
          report.lines.append(
            "note: \(latency.device) adds about \(Int(latency.ms.rounded())) ms after this before it's heard (not included)")
        }
        let timeline = Timeline.render(
          clip: clip, analysis: analysis, t0: t0, end: input.end, frames: merged.map { s in
            (time: s.isBefore ? min(s.time, -20_000) : s.time, picture: store.bitmap(s.index, rect: area))
          }, visual: visual, title: title)
        report.parts.append(("timeline.png", PNG.encode(timeline)))
        if options.wav { report.parts.append(("audio.wav", clip.wav())) }
      } else {
        report.lines.append("audio: none arrived\(input.audioSource == nil ? " (this host captures no sound for this content)" : "")")
      }
    }
    let s = input.scale
    let summary = CaptureSummary(
      fps: options.fps, changesOnly: options.changesOnly, span: Double(span) / 1000,
      region: PointRect(x: Double(area.x) / s, y: Double(area.y) / s, width: Double(area.width) / s, height: Double(area.height) / s),
      scale: s, trigger: input.trigger,
      cells: merged.enumerated().map { n, c in
        .init(time: Double(c.isBefore ? min(c.time, 0) : c.time) / 1000, before: c.isBefore, frame: options.frames ? "frame-\(n).png" : nil)
      },
      firstChange: firstChange.map { Double(rel(times[$0])) / 1000 }, settled: settled.map { Double(rel(times[$0])) / 1000 },
      stillMoving: stillMoving, gaps: summaryGaps, motion: summaryMotion, sounds: summarySounds)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    if let json = try? encoder.encode(summary) { report.parts.append(("capture.json", json)) }
    return report
  }

  /// Times (from t0) where a change starts after at least 100 ms without one.
  static func motionStarts(store: FrameStore, area: Rect, from first: Int, t0: UInt64) -> [Int64] {
    let times = store.times
    var starts: [Int64] = []
    var previous: UInt64?
    guard first < times.count else { return [] }
    for i in first..<times.count where !store.same(i - 1, i, in: area) {
      if previous == nil || times[i] - previous! > 100_000 { starts.append(Int64(times[i]) - Int64(t0)) }
      previous = times[i]
    }
    return starts
  }

  static func gapSummary(_ gaps: [Double], starts: [Int64]) -> String {
    guard !gaps.isEmpty else { return "none" }
    let sorted = gaps.sorted()
    let median = sorted[sorted.count / 2]
    var groups: [(Double, Int)] = []
    for g in gaps {
      if let i = groups.firstIndex(where: { abs($0.0 - g) < 2 }) { groups[i].1 += 1 } else { groups.append((g, 1)) }
    }
    groups.sort { $0.1 > $1.1 }
    var text = groups.prefix(4).map { String(format: "%.1f ms x%d", $0.0, $0.1) }.joined(separator: ", ")
    let long = zip(gaps, starts).filter { $0.0 > median * 1.6 }
    if !long.isEmpty {
      text += " (long at " + long.prefix(6).map { "\(ms($0.1)) ms" }.joined(separator: ", ") + ")"
    }
    return text
  }
}

/// `+133` style milliseconds from microseconds.
func ms(_ us: Int64, sign: Bool = true) -> String {
  let v = Double(us) / 1000
  let text = abs(v - v.rounded()) < 0.05 || abs(v) >= 100 ? String(Int(v.rounded())) : String(format: "%.1f", v)
  return sign && v >= 0 ? "+" + text : text
}

public struct VisualEvents {
  public var firstChange: Int64?
  public var settled: Int64?
  public var starts: [Int64]
}

/// A capture's facts as data (its `capture.json` part), so two captures can be compared later on the viewer's side:
/// times in milliseconds from t = 0, places in points.
public struct CaptureSummary: Codable, Sendable {
  public struct Cell: Codable, Sendable {
    public var time: Double
    public var before: Bool
    /// The cell's picture among the parts (`frames`).
    public var frame: String?
  }
  public struct MotionSummary: Codable, Sendable {
    /// "move" or "change".
    public var kind: String
    public var dx: Double
    public var dy: Double
    /// The part that moved.
    public var part: PointRect
    /// (time, progress) pairs.
    public var samples: [[Double]]
    public var curve: String?
    public var curveStart: Double?
    public var error: Double?

    init(_ motion: Motion, area: Rect, scale: Double) {
      switch motion.kind {
      case .move(let dx, let dy):
        kind = "move"
        self.dx = dx / scale
        self.dy = dy / scale
      case .change:
        kind = "change"
        dx = 0
        dy = 0
      }
      part = PointRect(
        x: Double(area.x) / scale, y: Double(area.y) / scale, width: Double(area.width) / scale,
        height: Double(area.height) / scale)
      samples = motion.samples.map { [Double($0.time) / 1000, $0.progress] }
      curve = motion.fit?.curve.description
      curveStart = motion.fit.map { Double($0.start) / 1000 }
      error = motion.fit?.error
    }
  }
  public struct Sound: Codable, Sendable {
    public var time: Double
    public var hz: Double
    public var db: Double
  }
  public var fps: Int
  public var changesOnly: Bool
  public var span: Double
  public var region: PointRect
  public var scale: Double
  public var trigger: String?
  public var cells: [Cell]
  public var firstChange: Double?
  public var settled: Double?
  public var stillMoving: Bool
  public var gaps: [Double]
  public var motion: MotionSummary?
  public var sounds: [Sound]
}
