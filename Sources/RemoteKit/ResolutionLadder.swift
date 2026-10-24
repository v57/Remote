import Foundation

/// Picks the stream's resolution step: the captured size, or a smaller picture the viewer upscales (MetalFX).
///
/// The signal is the encoder going hungry, not a pixel count. Text scrolling at 2560×1656 fit in 2 Mbps at 57 fps and
/// stayed sharper than any smaller step upscaled; text scrolling fast at the same bitrate made VideoToolbox's rate
/// control drop all but 8 frames a second, where 1280×828 kept 57 (an iPad over Wi-Fi, 2026-10-24). So the ladder steps
/// down when the encoder drops over a quarter of the frames it's given for two seconds in a row, and back up when the
/// bitrate has grown by 30% since then or the content has calmed to half the frame rate, for four seconds; failing
/// that it tries the larger step after 30 s, waiting twice as long each time that try goes hungry again.
struct ResolutionLadder {
  /// Fractions of the captured size (2560×1600 → 1600×1000 → 1280×800).
  static let steps = [1, 0.625, 0.5]
  /// Steps smaller than this on their longest side aren't used: below it, upscaling can't bring text back.
  static let smallestStep = 1280

  private(set) var scale = 1.0
  private var hungrySeconds = 0
  private var betterSeconds = 0
  private var secondsAtStep = 0
  /// The bitrate and frame rate when the ladder last stepped down.
  private var downAt: (bitrate: Int, fps: Int)?
  private var probeAfter = 30
  /// Whether the step up in effect is a try that may fail.
  private var probing = false

  /// `width`×`height` at `scale`, even on both sides (encoders want even sizes).
  static func size(width: Int, height: Int, scale: Double) -> (width: Int, height: Int) {
    guard scale < 1 else { return (width, height) }
    return (Int((Double(width) * scale / 2).rounded()) * 2, Int((Double(height) * scale / 2).rounded()) * 2)
  }

  /// One second's worth: frames given to the encoder and frames it put out, at `bitrate`, for a picture of
  /// `width`×`height`. Returns the new scale when it changes.
  mutating func second(bitrate: Int, submitted: Int, encoded: Int, width: Int, height: Int) -> Double? {
    let usable = Self.steps.filter { $0 == 1 || Double(max(width, height)) * $0 >= Double(Self.smallestStep) }
    let hungry = submitted >= 10 && Double(encoded) < Double(submitted) * 0.75
    hungrySeconds = hungry ? hungrySeconds + 1 : 0
    secondsAtStep += 1
    if hungrySeconds >= 2, let smaller = usable.first(where: { $0 < scale }) {
      // A try that went hungry at once waits twice as long before the next one.
      if probing, secondsAtStep <= 10 { probeAfter = min(probeAfter * 2, 240) } else if !probing { probeAfter = 30 }
      downAt = (bitrate, submitted)
      return move(to: smaller, probe: false)
    }
    if probing, secondsAtStep > 10 { probing = false }
    guard scale < 1, !hungry, let larger = usable.last(where: { $0 > scale }) else {
      betterSeconds = 0
      return nil
    }
    let better = downAt.map { bitrate * 10 >= $0.bitrate * 13 || submitted * 2 <= $0.fps } ?? true
    betterSeconds = better ? betterSeconds + 1 : 0
    if betterSeconds >= 4 { return move(to: larger, probe: false) }
    if secondsAtStep >= probeAfter { return move(to: larger, probe: true) }
    return nil
  }

  private mutating func move(to scale: Double, probe: Bool) -> Double {
    self.scale = scale
    probing = probe
    hungrySeconds = 0
    betterSeconds = 0
    secondsAtStep = 0
    return scale
  }
}
