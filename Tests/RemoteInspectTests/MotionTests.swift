import Foundation
import Testing
import RemoteCore
@testable import RemoteInspect

@Test func cardMotion() {
  // A 100 px card sliding 600 px right with easeInOut over 10 frames, on a plain background with a static label.
  let store = FrameStore()
  let curve = Curve.bezier("easeInOut", 0.42, 0, 0.58, 1, duration: 0.4)
  for i in 0...12 {
    var b = Bitmap(width: 1000, height: 300, fill: Color(hex: 0xF2F2F7))
    b.text("Static", at: 10, 10, .black, scale: 3)
    let p = curve.value(at: Double(i) * 0.04)
    b.fill(Rect(x: 50 + Int(600 * p), y: 150, width: 100, height: 60), Color(hex: 0xFF375F))
    b.pixels.withUnsafeBytes { raw in
      store.add(PixelFrame(base: raw.baseAddress!, width: 1000, height: 300, bytesPerRow: 4000, time: UInt64(i) * 40_000))
    }
  }
  let part = store.movingPart(from: 1, through: 12, in: Rect(x: 0, y: 0, width: 1000, height: 300))!
  let motion = Motion.analyze(store: store, area: part, from: 0, through: 10, t0: 0, scale: 1)!
  guard case .move(let dx, let dy) = motion.kind else {
    Issue.record("not a move: \(motion.line)")
    return
  }
  #expect(abs(dx - 600) < 6 && abs(dy) < 2)
  #expect(motion.fit?.curve.description == "easeInOut 0.40 s")
  #expect(part.x <= 50 && part.x + part.width >= 750)
}
