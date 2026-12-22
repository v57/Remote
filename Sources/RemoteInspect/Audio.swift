import Foundation
import RemoteCore
#if canImport(Android)
import Android
#endif

/// Sound in one piece: interleaved float samples from `start` (on `Clock`), gaps between chunks filled with silence.
public struct AudioClip: Sendable {
  public var samples: [Float]
  public var channels: Int
  public var sampleRate: Double
  public var start: UInt64

  public init(samples: [Float], channels: Int, sampleRate: Double, start: UInt64) {
    self.samples = samples
    self.channels = max(channels, 1)
    self.sampleRate = sampleRate
    self.start = start
  }

  /// The chunks laid out on their times, with silence from `from` and through `through` where no chunk is: a
  /// loopback delivers nothing while nothing plays, so a sound at the capture's start still has quiet before it.
  public init?(chunks: [AudioChunk], from: UInt64? = nil, through: UInt64? = nil) {
    let sorted = chunks.sorted { $0.time < $1.time }
    guard let first = sorted.first else { return nil }
    let channels = max(first.channels, 1)
    let rate = first.sampleRate
    let start = min(first.time, from ?? first.time)
    let lastEnd = sorted.map { $0.time + UInt64(Double($0.samples.count / max($0.channels, 1)) / rate * 1_000_000) }.max()!
    let end = max(lastEnd, through ?? lastEnd)
    let frames = Int(Double(end - start) / 1_000_000 * rate) + 1
    guard frames > 0, frames < Int(rate * 120) else { return nil }
    var out = [Float](repeating: 0, count: frames * channels)
    for chunk in sorted where chunk.channels == channels {
      let offset = Int((Double(chunk.time - start) / 1_000_000 * rate).rounded())
      for i in 0..<min(chunk.samples.count, out.count - offset * channels) where offset * channels + i >= 0 {
        out[offset * channels + i] = chunk.samples[i]
      }
    }
    self.init(samples: out, channels: channels, sampleRate: rate, start: start)
  }

  public var frameCount: Int { samples.count / channels }

  /// Each frame's loudest channel, in absolute value.
  public var mono: [Float] {
    var out = [Float](repeating: 0, count: frameCount)
    for i in 0..<frameCount {
      var m: Float = 0
      for c in 0..<channels { m = max(m, abs(samples[i * channels + c])) }
      out[i] = m
    }
    return out
  }

  /// The channels averaged, signed (for spectra).
  public var mixed: [Float] {
    var out = [Float](repeating: 0, count: frameCount)
    for i in 0..<frameCount {
      var s: Float = 0
      for c in 0..<channels { s += samples[i * channels + c] }
      out[i] = s / Float(channels)
    }
    return out
  }

  /// The time (on `Clock`) of sample frame `i`.
  public func time(ofFrame i: Int) -> UInt64 { start + UInt64(Double(i) / sampleRate * 1_000_000) }

  /// Sample frame at a time on `Clock` (clamped).
  public func frame(at time: UInt64) -> Int {
    guard time > start else { return 0 }
    return min(frameCount, Int(Double(time - start) / 1_000_000 * sampleRate))
  }

  /// A 16-bit PCM WAV file.
  public func wav() -> Data {
    var d = Data()
    func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
    func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
    let bytes = samples.count * 2
    d.append(contentsOf: Array("RIFF".utf8))
    u32(UInt32(36 + bytes))
    d.append(contentsOf: Array("WAVEfmt ".utf8))
    u32(16)
    u16(1)
    u16(UInt16(channels))
    u32(UInt32(sampleRate))
    u32(UInt32(sampleRate) * UInt32(channels) * 2)
    u16(UInt16(channels * 2))
    u16(16)
    d.append(contentsOf: Array("data".utf8))
    u32(UInt32(bytes))
    for s in samples { u16(UInt16(bitPattern: Int16(max(-1, min(1, s)) * 32767))) }
    return d
  }
}

/// A radix-2 FFT, enough for spectrograms and onset detection.
public enum FFT {
  /// Magnitudes of the first n/2 bins of `input` (n a power of two) under a Hann window.
  public static func magnitudes(_ input: ArraySlice<Float>, size n: Int) -> [Float] {
    var re = [Float](repeating: 0, count: n)
    var im = [Float](repeating: 0, count: n)
    var i = 0
    for v in input.prefix(n) {
      re[i] = v * (0.5 - 0.5 * cos(2 * Float.pi * Float(i) / Float(n - 1)))
      i += 1
    }
    transform(&re, &im)
    return (0..<(n / 2)).map { sqrt(re[$0] * re[$0] + im[$0] * im[$0]) / Float(n / 4) }
  }

  public static func transform(_ re: inout [Float], _ im: inout [Float]) {
    let n = re.count
    var j = 0
    for i in 1..<n {
      var bit = n >> 1
      while j & bit != 0 {
        j ^= bit
        bit >>= 1
      }
      j |= bit
      if i < j {
        re.swapAt(i, j)
        im.swapAt(i, j)
      }
    }
    var length = 2
    while length <= n {
      let angle = -2 * Float.pi / Float(length)
      let wr = cos(angle)
      let wi = sin(angle)
      var start = 0
      while start < n {
        var cr: Float = 1
        var ci: Float = 0
        for k in 0..<(length / 2) {
          let a = start + k
          let b = a + length / 2
          let tr = re[b] * cr - im[b] * ci
          let ti = re[b] * ci + im[b] * cr
          re[b] = re[a] - tr
          im[b] = im[a] - ti
          re[a] += tr
          im[a] += ti
          let next = cr * wr - ci * wi
          ci = cr * wi + ci * wr
          cr = next
        }
        start += length
      }
      length <<= 1
    }
  }
}

/// Where sounds start in a clip, how loud they are, and what else the clip shows (clipping, silence, channels).
public struct AudioAnalysis {
  public struct Onset: Sendable, Equatable {
    /// Microseconds from t0.
    public var time: Int64
    public var peakDB: Double
    public var frequency: Double
  }

  public let clip: AudioClip
  public let t0: UInt64
  public private(set) var onsets: [Onset] = []
  public private(set) var peakDB: Double = -120
  public private(set) var clipped = 0
  /// When the sound fades out for good (from t0), if it does.
  public private(set) var silentFrom: Int64?
  public private(set) var channelsMatch = true
  public private(set) var outOfPhase = false

  public init(clip: AudioClip, t0: UInt64) {
    self.clip = clip
    self.t0 = t0
    analyze()
  }

  static func db(_ v: Float) -> Double { v <= 1e-6 ? -120 : 20 * log10(Double(v)) }

  mutating func analyze() {
    let mono = clip.mono
    guard !mono.isEmpty else { return }
    let peak = mono.max() ?? 0
    peakDB = Self.db(peak)
    clipped = mono.lazy.filter { $0 >= 0.999 }.count
    if clip.channels >= 2 {
      var same = true
      var dot: Double = 0
      var a2: Double = 0
      var b2: Double = 0
      for i in 0..<clip.frameCount {
        let a = clip.samples[i * clip.channels]
        let b = clip.samples[i * clip.channels + 1]
        if abs(a - b) > 1e-4 { same = false }
        dot += Double(a * b)
        a2 += Double(a * a)
        b2 += Double(b * b)
      }
      channelsMatch = same
      outOfPhase = a2 > 0 && b2 > 0 && dot / sqrt(a2 * b2) < -0.5
    }
    // Spectral flux on log magnitudes: a jump in energy across the bins is a sound starting.
    let mixed = clip.mixed
    let n = 1024
    let hop = 256
    var flux: [Float] = []
    var previous: [Float]?
    var start = 0
    while start + n <= mixed.count {
      let mags = FFT.magnitudes(mixed[start..<(start + n)], size: n).map { log(1 + 100 * $0) }
      if let previous {
        var f: Float = 0
        for k in 0..<mags.count { f += max(0, mags[k] - previous[k]) }
        flux.append(f)
      } else {
        flux.append(0)
      }
      previous = mags
      start += hop
    }
    guard !flux.isEmpty else { return }
    let sortedFlux = flux.sorted()
    let floor = sortedFlux[sortedFlux.count / 2]
    let top = sortedFlux.last ?? 0
    let threshold = max(floor * 3, top * 0.15, 0.5)
    var lastOnset: Int?
    for i in 1..<max(flux.count - 1, 1) where flux[i] > threshold && flux[i] >= flux[i - 1] && flux[i] >= flux[i + 1] {
      let frameStart = i * hop
      if let lastOnset, frameStart - lastOnset <= Int(clip.sampleRate * 0.05) { continue }
      // Refine to the sample where the sound first reaches a tenth of its peak in the next 60 ms.
      let searchFrom = max(0, frameStart - hop)
      let peakEnd = min(mono.count, frameStart + n + Int(clip.sampleRate * 0.06))
      let localPeak = mono[searchFrom..<peakEnd].max() ?? 0
      guard Self.db(localPeak) > -50 else { continue }
      // A sound starting gets louder; a sound cut off splatters across the spectrum too, but goes quiet.
      let span = Int(clip.sampleRate * 0.03)
      func energy(_ r: Range<Int>) -> Float {
        let c = r.clamped(to: 0..<mono.count)
        return c.isEmpty ? 0 : mono[c].reduce(0) { $0 + $1 * $1 } / Float(c.count)
      }
      guard energy(frameStart..<(frameStart + n + span)) > 1.5 * energy((frameStart - span)..<frameStart) + 1e-7 else { continue }
      let onsetSample = (searchFrom..<peakEnd).first { mono[$0] >= localPeak * 0.1 } ?? frameStart
      let peakWindow = mono[onsetSample..<min(mono.count, onsetSample + Int(clip.sampleRate * 0.1))]
      let spectrumStart = min(onsetSample, max(0, mixed.count - 4096))
      let spectrum = FFT.magnitudes(mixed[spectrumStart..<min(mixed.count, spectrumStart + 4096)], size: 4096)
      let bin = spectrum.indices.dropFirst(2).max { spectrum[$0] < spectrum[$1] } ?? 0
      onsets.append(
        Onset(
          time: Int64(clip.time(ofFrame: onsetSample)) - Int64(t0), peakDB: Self.db(peakWindow.max() ?? 0),
          frequency: Double(bin) * clip.sampleRate / 4096))
      lastOnset = onsetSample
    }
    // Silent for good: the last loud sample (above -60 dBFS), when the clip goes on 100 ms past it.
    if let last = mono.lastIndex(where: { $0 > 0.001 }), mono.count - last > Int(clip.sampleRate * 0.1) {
      silentFrom = Int64(clip.time(ofFrame: last + 1)) - Int64(t0)
    }
  }

  public func lines(source: String?, visual: VisualEvents, frameInterval: Double) -> [String] {
    var out: [String] = []
    let kHz = clip.sampleRate / 1000
    out.append(
      "audio: \(kHz == kHz.rounded() ? String(Int(kHz)) : String(format: "%.1f", kHz)) kHz \(clip.channels == 1 ? "mono" : clip.channels == 2 ? "stereo" : "\(clip.channels) channels")"
        + "\(source.map { " from " + $0 } ?? ""), peak \(Int(peakDB.rounded())) dBFS")
    if onsets.isEmpty {
      out.append(peakDB < -60 ? "audio: silent" : "audio: sound throughout, no distinct starts")
    } else {
      out.append(
        "sounds start: "
          + onsets.prefix(12).map { "\(ms($0.time)) ms (peak \(Int($0.peakDB.rounded())) dBFS, \(Self.hz($0.frequency)))" }
          .joined(separator: ", "))
    }
    var notes: [String] = []
    if clipped > 0 { notes.append("\(clipped) samples clip") } else { notes.append("no clipping") }
    if let silentFrom { notes.append("silent from \(ms(silentFrom)) ms") }
    if clip.channels >= 2 { notes.append(outOfPhase ? "channels out of phase" : channelsMatch ? "channels identical (mono)" : "stereo") }
    out.append("audio: " + notes.joined(separator: ", "))
    // Each sound against the nearest thing that happened on screen.
    var events: [(String, Int64)] = []
    if let f = visual.firstChange { events.append(("first change", f)) }
    for s in visual.starts where s != visual.firstChange { events.append(("change starting", s)) }
    if let s = visual.settled { events.append(("settled", s)) }
    if !events.isEmpty, !onsets.isEmpty {
      var matches: [String] = []
      for onset in onsets.prefix(12) {
        guard let nearest = events.min(by: { abs($0.1 - onset.time) < abs($1.1 - onset.time) }) else { continue }
        let delta = onset.time - nearest.1
        let verdict =
          abs(Double(delta)) <= frameInterval ? "in sync" : delta > 0 ? "sound \(ms(abs(delta), sign: false)) ms late"
          : "sound \(ms(abs(delta), sign: false)) ms early"
        matches.append("\(ms(onset.time)) ms <-> \(nearest.0) \(ms(nearest.1)) ms (\(verdict))")
      }
      out.append("match: " + matches.joined(separator: "; "))
    }
    return out
  }

  static func hz(_ f: Double) -> String { f >= 1000 ? String(format: "%.1f kHz", f / 1000) : "\(Int(f.rounded())) Hz" }
}
