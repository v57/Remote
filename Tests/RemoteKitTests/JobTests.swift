import Foundation
import Testing
@testable import RemoteCapture
@testable import RemoteCore
@testable import RemoteInput
@testable import RemoteKit
@testable import RemoteTransport

/// Collects a viewer's job results and their parts.
final class JobProbe: @unchecked Sendable {
  let lock = NSLock()
  var parts: [UInt32: [UInt8: Data]] = [:]
  var results: [UInt32: JobResult] = [:]

  func attach(_ viewer: RemoteViewer) {
    viewer.onJobData = { [self] d in
      lock.withLock {
        var part = parts[d.id, default: [:]][d.part] ?? Data(count: Int(d.total))
        part.replaceSubrange(Int(d.offset)..<(Int(d.offset) + d.bytes.count), with: d.bytes)
        parts[d.id, default: [:]][d.part] = part
      }
    }
    viewer.onJobResult = { [self] r in lock.withLock { results[r.id] = r } }
  }

  func run(_ viewer: RemoteViewer, _ command: String, timeout: Double = 20) async -> (JobResult, [String: Data])? {
    let id = viewer.runJob(command)
    guard await waitUntil(timeout, { lock.withLock { results[id] != nil } }) else { return nil }
    return lock.withLock {
      let r = results[id]!
      var named: [String: Data] = [:]
      for (n, p) in r.parts.enumerated() { named[p.name] = parts[id]?[UInt8(n)] }
      return (r, named)
    }
  }
}

/// The agent tools end to end over loopback, against the demo app: an agent token instead of pairing, elements,
/// a cropped still at an anchored corner, and a capture of the card's slide with its sounds.
@Suite(.serialized) struct JobTests {
  @Test func demoJobsOverLoopback() async throws {
    var configuration = RemoteHost.Configuration(deviceName: "Test Mac", fingerprint: "loopback-host", fps: 60)
    configuration.agentToken = "secret"
    let host = RemoteHost(
      configuration: configuration, trust: MemoryTrustStore(), injector: RecordingInjector(),
      makeSource: { DemoSource() })
    let requests = PairingRequests()
    host.onPairingRequest = { requests.add($0) }
    let (hostSide, viewerSide) = LoopbackTransport.pair()
    let viewer = RemoteViewer(deviceName: "Agent", connection: viewerSide, trust: MemoryTrustStore())
    viewer.token = "secret"
    let probe = ViewerProbe()
    probe.attach(viewer)
    let jobs = JobProbe()
    jobs.attach(viewer)
    host.accept(hostSide)
    viewer.start()
    defer { viewer.close() }

    // The token lets it in without asking.
    #expect(await waitUntil { probe.streaming })
    #expect(requests.first == nil)

    let elements = try #require(await jobs.run(viewer, "elements"))
    #expect(elements.0.ok)
    #expect(elements.0.text.contains("@5 button \"Animate\" 796,532 140x44 pt"))

    // A quarter of the content's pixels by default; scale 1 for full detail.
    let small = try #require(await jobs.run(viewer, "shot region br 300x80"))
    #expect(small.0.text.hasPrefix("ok shot 150x40 px region 660,520 300x80 pt"))
    let shot = try #require(await jobs.run(viewer, "shot region br 300x80 scale 1"))
    #expect(shot.0.text.hasPrefix("ok shot 600x160 px region 660,520 300x80 pt"))
    #expect(shot.1["shot.png"].map { $0.count > 100 } == true)

    let started = Date()
    let capture = try #require(await jobs.run(viewer, "capture fps 30 for 600ms audio then click \"Animate\"", timeout: 120))
    // The report is quick (RemoteInspect is optimized in debug builds too).
    #expect(Date().timeIntervalSince(started) < 5)
    #expect(capture.0.ok, "\(capture.0.text)")
    let text = capture.0.text
    #expect(text.contains("pt right; closest curve easeInOut 0.40 s"), "\(text)")
    #expect(text.contains("sounds start: +20"), "\(text)")
    #expect(capture.1["sheet.png"] != nil && capture.1["timeline.png"] != nil && capture.1["capture.json"] != nil)

    let failed = try #require(await jobs.run(viewer, "waitfor \"Nothing\" max 200ms"))
    #expect(!failed.0.ok)
  }
}
