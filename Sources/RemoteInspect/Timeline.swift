import Foundation

/// The frames of a capture on a time axis, with the sound under them as a waveform and a spectrogram, so what was
/// heard lines up with what was shown. One image within the agent's size limits.
public enum Timeline {
  static let width = 1568
  static let margin = 12
  static let axisLabels = 64
  static let waveHeight = 90
  static let spectrumHeight = 200

  public static func render(
    clip: AudioClip, analysis: AudioAnalysis, t0: UInt64, end: UInt64, frames: [(time: Int64, picture: Bitmap)],
    visual: VisualEvents, title: String
  ) -> Bitmap {
    let left = margin + axisLabels
    let right = width - margin
    let plot = right - left
    // From a little before the trigger (an earlier "before" frame sits at the left edge) to the end.
    let tEnd = max(Int64(end) - Int64(t0), 10_000)
    let tStart = -max(50_000, tEnd / 10)
    func x(_ t: Int64) -> Int { left + Int(Double(max(t, tStart) - tStart) / Double(tEnd - tStart) * Double(plot)) }

    // Thumbnails: evenly spaced, as many as fit at a readable size (every k-th frame), each with a line to its time.
    let shown = max(1, min(frames.count, plot / 130))
    let picks = shown == 1 ? [0] : (0..<shown).map { $0 * (frames.count - 1) / (shown - 1) }
    let slot = plot / shown
    let aspect = Double(frames.first?.picture.height ?? 1) / Double(max(frames.first?.picture.width ?? 1, 1))
    var thumbWidth = slot - 8
    let thumbHeight = min(150, max(24, Int(Double(thumbWidth) * aspect)))
    thumbWidth = min(thumbWidth, Int(Double(thumbHeight) / max(aspect, 0.01)))

    let header = margin + 26
    let thumbsTop = header
    let leadersTop = thumbsTop + thumbHeight + 14
    let eventsTop = leadersTop + 24
    let waveTop = eventsTop + 22
    let spectrumTop = waveTop + waveHeight + 8
    let axisTop = spectrumTop + spectrumHeight + 4
    let height = axisTop + 30 + margin
    var page = Bitmap(width: width, height: height, fill: .page)
    page.text(title + " - sound", at: margin, margin + 2, .label)

    // Frame times as faint lines through the strips.
    for f in frames { page.fill(Rect(x: x(f.time), y: eventsTop, width: 1, height: axisTop - eventsTop), Color.dim.with(alpha: 70)) }
    for (n, index) in picks.enumerated() {
      let f = frames[index]
      let picture = f.picture.scaled(width: max(thumbWidth, 1), height: thumbHeight)
      let px = left + n * slot + (slot - picture.width) / 2
      page.draw(picture, at: px, thumbsTop)
      let label = f.time < tStart ? "before" : ms(f.time)
      page.text(label, at: px, thumbsTop + thumbHeight + 2, .dim)
      page.line(from: (px + picture.width / 2, leadersTop), to: (x(f.time), eventsTop - 1), Color.label.with(alpha: 150))
    }
    // Waveform: the loudest sample per column, on a linear scale with a -6 dB line.
    page.fill(Rect(x: left, y: waveTop, width: plot, height: waveHeight), .panel)
    let mid = waveTop + waveHeight / 2
    for gy in [0.5, -0.5] { page.fill(Rect(x: left, y: mid - Int(gy * Double(waveHeight / 2)), width: plot, height: 1), Color.dim.with(alpha: 60)) }
    page.text("-6dB", at: margin, mid - waveHeight / 4 - 7, .dim)
    let mono = clip.mono
    for column in 0..<plot {
      let t0c = tStart + Int64(Double(column) / Double(plot) * Double(tEnd - tStart))
      let t1c = tStart + Int64(Double(column + 1) / Double(plot) * Double(tEnd - tStart))
      let a = clip.frame(at: UInt64(max(Int64(t0) + t0c, 0)))
      let b = max(clip.frame(at: UInt64(max(Int64(t0) + t1c, 0))), a + 1)
      guard a < mono.count else { continue }
      let peak = mono[a..<min(b, mono.count)].max() ?? 0
      let h = Int(Double(min(peak, 1)) * Double(waveHeight / 2))
      if h > 0 { page.fill(Rect(x: left + column, y: mid - h, width: 1, height: 2 * h), Color(hex: 0x64D2FF)) }
    }
    page.fill(Rect(x: left, y: mid, width: plot, height: 1), .dim)

    // Spectrogram: short-time spectra on a log frequency axis, -100 to -10 dB.
    let mixed = clip.mixed
    let fft = 2048
    let slices = min(plot, 480)
    let minHz = 50.0
    let maxHz = min(16_000, clip.sampleRate / 2)
    var spectrum = [[Float]](repeating: [], count: slices)
    for s in 0..<slices {
      let t = tStart + Int64((Double(s) + 0.5) / Double(slices) * Double(tEnd - tStart))
      let center = clip.frame(at: UInt64(max(Int64(t0) + t, 0)))
      let from = center - fft / 2
      guard from >= 0, from + fft <= mixed.count else { continue }
      spectrum[s] = FFT.magnitudes(mixed[from..<(from + fft)], size: fft)
    }
    for row in 0..<spectrumHeight {
      let f0 = minHz * pow(maxHz / minHz, Double(spectrumHeight - row - 1) / Double(spectrumHeight))
      let f1 = minHz * pow(maxHz / minHz, Double(spectrumHeight - row) / Double(spectrumHeight))
      let b0 = max(1, Int(f0 / clip.sampleRate * Double(fft)))
      let b1 = max(b0 + 1, Int(f1 / clip.sampleRate * Double(fft)))
      for column in 0..<plot {
        let s = column * slices / plot
        let mags = spectrum[s]
        var value: Float = 0
        if !mags.isEmpty { for b in b0..<min(b1, mags.count) { value = max(value, mags[b]) } }
        let db = AudioAnalysis.db(value)
        page.set(left + column, spectrumTop + row, magma((db + 100) / 90))
      }
    }
    for hz in [100.0, 1000, 10_000] where hz < maxHz {
      let y = spectrumTop + spectrumHeight - 1 - Int(log(hz / minHz) / log(maxHz / minHz) * Double(spectrumHeight))
      page.fill(Rect(x: left - 4, y: y, width: 4, height: 1), .dim)
      page.text(hz >= 1000 ? "\(Int(hz / 1000))k" : "\(Int(hz))", at: margin, y - 7, .dim)
    }
    page.text("Hz", at: margin, spectrumTop + spectrumHeight - 14, .dim)

    // What happened: screen events in yellow, sound starts in red.
    var labels: [(Int, String, Color)] = []
    if let f = visual.firstChange { labels.append((x(f), "change", .marker)) }
    for s in visual.starts where s != visual.firstChange { labels.append((x(s), "change", .marker)) }
    if let s = visual.settled { labels.append((x(s), "settled", .added)) }
    for onset in analysis.onsets { labels.append((x(onset.time), "sound \(ms(onset.time))", .accent)) }
    var lastLabelEnd = Int.min
    for (lx, text, color) in labels.sorted(by: { $0.0 < $1.0 }) {
      page.fill(Rect(x: lx, y: eventsTop, width: 2, height: axisTop - eventsTop), color.with(alpha: 200))
      let size = PixelFont.size(text)
      let tx = lx + 4 > lastLabelEnd ? lx + 4 : lastLabelEnd + 6
      if tx + size.width < width - margin {
        page.text(text, at: tx, eventsTop + 2, color)
        lastLabelEnd = tx + size.width
      }
    }
    // t = 0, the trigger.
    page.fill(Rect(x: x(0), y: thumbsTop, width: 2, height: axisTop - thumbsTop), .white)

    // The time axis.
    page.fill(Rect(x: left, y: axisTop, width: plot, height: 1), .label)
    let span = Double(tEnd - tStart) / 1000
    let tickStep = [10.0, 20, 50, 100, 200, 500, 1000, 2000, 5000].first { span / $0 <= 14 } ?? 10_000
    var tick = (Double(tStart) / 1000 / tickStep).rounded(.up) * tickStep
    while tick <= Double(tEnd) / 1000 {
      let tx = x(Int64(tick * 1000))
      page.fill(Rect(x: tx, y: axisTop, width: 1, height: 6), .label)
      let text = tick == 0 ? "0" : (tick > 0 ? "+" : "") + String(Int(tick))
      let textWidth = PixelFont.size(text).width
      page.text(text, at: min(tx - textWidth / 2, width - margin - textWidth), axisTop + 9, .label)
      tick += tickStep
    }
    page.text("ms", at: margin, axisTop + 9, .dim)
    return page
  }

  /// A dark-to-bright ramp (like matplotlib's magma) for 0...1.
  static func magma(_ v: Double) -> Color {
    let stops: [(Double, Double, Double)] = [(0, 0, 4), (40, 11, 84), (114, 31, 129), (183, 55, 121), (241, 96, 93), (254, 176, 120), (252, 253, 191)]
    let x = min(max(v, 0), 1) * Double(stops.count - 1)
    let i = min(Int(x), stops.count - 2)
    let f = x - Double(i)
    let a = stops[i]
    let b = stops[i + 1]
    return Color(
      r: UInt8(a.0 + (b.0 - a.0) * f), g: UInt8(a.1 + (b.1 - a.1) * f), b: UInt8(a.2 + (b.2 - a.2) * f))
  }
}
