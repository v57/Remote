import Foundation
import RemoteCore

/// Sends a frame's datagrams spread over part of the frame interval instead of in one burst.
///
/// A whole frame sent at once overflows a Wi-Fi access point's queue: on an iPad over Wi-Fi, unpaced 20 Mbps
/// video lost 10–13% of its datagrams and the round trip jumped from 7 to 116 ms (2026-10-24). Each frame drains
/// within half a frame interval, at no less than 1.5× and no more than 4× the bitrate; a backlog longer than
/// `maxDelay` is sent faster rather than let latency grow.
final class DatagramPacer: @unchecked Sendable {
  private let send: @Sendable (Data) -> Void
  private let condition = NSCondition()
  private var queue: [Data] = []
  private var head = 0
  private var queuedBytes = 0
  private var bytesPerSecond: Double = 1
  private var running = true
  private let maxDelay = 0.05
  /// The most of an overslept wait made up for at once (20 ms); a longer gap (an empty queue) starts afresh.
  private static let maxCatchUp: UInt64 = 20_000_000

  init(send: @escaping @Sendable (Data) -> Void) {
    self.send = send
    let thread = Thread { [weak self] in self?.run() }
    thread.name = "dev.v57.remote.pacer"
    thread.qualityOfService = .userInteractive
    thread.start()
  }

  /// Queues one frame's datagrams. `interval` is the frame interval, `bitrate` the encoder's target in bits/s.
  func enqueue(_ packets: [Data], interval: Double, bitrate: Int) {
    let bytes = packets.reduce(0) { $0 + $1.count }
    condition.lock()
    queue.append(contentsOf: packets)
    queuedBytes += bytes
    let floor = Double(bitrate) / 8 * 1.5
    let ceiling = max(Double(bitrate) / 8 * 4, Double(queuedBytes) / maxDelay)
    bytesPerSecond = min(max(Double(queuedBytes) / (interval / 2), floor), ceiling)
    condition.signal()
    condition.unlock()
  }

  /// Sends `packets` before anything queued (resends a viewer asked for: a frame waits on them).
  func enqueueFirst(_ packets: [Data]) {
    condition.lock()
    queue.insert(contentsOf: packets, at: head)
    queuedBytes += packets.reduce(0) { $0 + $1.count }
    condition.signal()
    condition.unlock()
  }

  func stop() {
    condition.lock()
    running = false
    queue.removeAll()
    head = 0
    queuedBytes = 0
    condition.signal()
    condition.unlock()
  }

  private func run() {
    var next = DispatchTime.now().uptimeNanoseconds
    while true {
      condition.lock()
      while running && head == queue.count { condition.wait() }
      guard running else { condition.unlock(); return }
      // Slots of about half a millisecond: a few datagrams each, so the thread wakes at most ~2000 times a second.
      // A sleep that overshoots goes into the next slot, up to `maxCatchUp` of it, instead of being lost: Windows
      // wakes a sleeping thread every 1–16 ms, which held the pacer to one slot per wake-up, ~400 KB/s, too slow for
      // a keyframe to reach a viewer before it gave up on the frame (2026-10-29).
      let rate = bytesPerSecond
      let now = DispatchTime.now().uptimeNanoseconds
      if now > next + Self.maxCatchUp { next = now }
      let late = Double(now > next ? now - next : 0) / 1_000_000_000
      let slotBytes = max(1200.0, rate * (0.0005 + late))
      var batch: [Data] = []
      var batchBytes = 0
      while head < queue.count, batch.isEmpty || Double(batchBytes + queue[head].count) <= slotBytes {
        batch.append(queue[head])
        batchBytes += queue[head].count
        head += 1
      }
      queuedBytes -= batchBytes
      if head > 4096 {
        queue.removeFirst(head)
        head = 0
      }
      condition.unlock()

      if next > now { Self.sleep(nanoseconds: next - now) }
      for packet in batch { send(packet) }
      next += UInt64(Double(batchBytes) / rate * 1_000_000_000)
    }
  }

  private static func sleep(nanoseconds: UInt64) {
    #if os(Windows)
    Thread.sleep(forTimeInterval: Double(nanoseconds) / 1_000_000_000)
    #else
    var request = timespec(tv_sec: Int(nanoseconds / 1_000_000_000), tv_nsec: Int(nanoseconds % 1_000_000_000))
    nanosleep(&request, nil)
    #endif
  }
}
