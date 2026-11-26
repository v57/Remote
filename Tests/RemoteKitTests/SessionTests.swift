import CoreVideo
import Foundation
import Network
import Testing
@testable import RemoteCapture
@testable import RemoteCore
@testable import RemoteInput
@testable import RemoteKit
@testable import RemoteTransport

/// Collects what a viewer sees, for assertions.
final class ViewerProbe: @unchecked Sendable {
  let lock = NSLock()
  var states: [RemoteViewer.State] = []
  var frameNumbers: [UInt32] = []
  var pairingCodes: [String] = []
  var regions: [NormalizedRect] = []
  var sizes: [CGSize] = []

  var lastInfo: StreamInfo? {
    lock.withLock { states.reversed().lazy.compactMap { if case .streaming(let info) = $0 { info } else { nil } }.first }
  }

  func attach(_ viewer: RemoteViewer) {
    viewer.onStateChange = { [self] state in
      lock.withLock {
        states.append(state)
        if case .pairing(let code, _) = state { pairingCodes.append(code) }
      }
    }
    viewer.onFrame = { [self] frame in
      let n = SyntheticSource.readFrameNumber(from: frame.image as! CVPixelBuffer)
      lock.withLock {
        if let n { frameNumbers.append(n) }
        regions.append(frame.region)
        sizes.append(CGSize(width: frame.width, height: frame.height))
      }
    }
  }

  var frames: [UInt32] { lock.withLock { frameNumbers } }
  var streaming: Bool { lock.withLock { states.contains { if case .streaming = $0 { true } else { false } } } }
  var closed: Bool { lock.withLock { states.contains { if case .closed = $0 { true } else { false } } } }
  var last: RemoteViewer.State? { lock.withLock { states.last } }
}

final class StatsProbe: @unchecked Sendable {
  private let lock = NSLock()
  private var stats: [RemoteViewer.Stats] = []
  func add(_ s: RemoteViewer.Stats) { lock.withLock { stats.append(s) } }
  var last: RemoteViewer.Stats? { lock.withLock { stats.last } }
}

final class Counter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0
  func increment() { lock.withLock { count += 1 } }
  var value: Int { lock.withLock { count } }
}

/// A viewer's store that knows the loopback host, as after pairing with it once.
func knownHost() -> MemoryTrustStore { MemoryTrustStore(["loopback-host": "Test Mac"]) }

func waitUntil(_ timeout: Double = 10, _ condition: () -> Bool) async -> Bool {
  let deadline = Date().addingTimeInterval(timeout)
  while Date() < deadline {
    if condition() { return true }
    try? await Task.sleep(for: .milliseconds(20))
  }
  return condition()
}

@Suite(.serialized) struct SessionTests {
  func makeHost(trust: TrustStore, injector: RecordingInjector) -> RemoteHost {
    RemoteHost(
      configuration: .init(deviceName: "Test Mac", fps: 60),
      trust: trust, injector: injector, makeSource: { SyntheticSource(width: 640, height: 360) })
  }

  @Test func pairsStreamsAndInjectsOverLoopback() async throws {
    let injector = RecordingInjector()
    let host = makeHost(trust: MemoryTrustStore(), injector: injector)
    let requests = PairingRequests()
    host.onPairingRequest = { requests.add($0) }
    let (hostSide, viewerSide) = LoopbackTransport.pair()
    let viewer = RemoteViewer(deviceName: "Test iPad", connection: viewerSide, trust: knownHost())
    let probe = ViewerProbe()
    probe.attach(viewer)
    host.accept(hostSide)
    viewer.start()

    // An unknown viewer waits for the user; both sides show the same code.
    #expect(await waitUntil { requests.first != nil })
    let request = try #require(requests.first)
    #expect(request.deviceName == "Test iPad")
    #expect(await waitUntil { probe.lock.withLock { !probe.pairingCodes.isEmpty } })
    #expect(probe.lock.withLock { probe.pairingCodes } == [request.code])
    #expect(probe.frames.isEmpty)
    request.approve()

    #expect(await waitUntil { probe.frames.count >= 30 })
    let frames = probe.frames
    #expect(zip(frames, frames.dropFirst()).allSatisfy { $0 < $1 }, "frames arrive in order")

    viewer.send(.pointerButton(.left, down: true, x: 0.5, y: 0.25, clicks: 1))
    viewer.send(.key(usage: 0x04, down: true, modifiers: [.command]))
    #expect(await waitUntil { injector.events.count == 2 })
    #expect(injector.events.first == .pointerButton(.left, down: true, x: 0.5, y: 0.25, clicks: 1))
    viewer.close()
  }

  @Test func trustedViewerSkipsPairing() async {
    let trust = MemoryTrustStore(["loopback-viewer": "Test iPad"])
    let host = makeHost(trust: trust, injector: RecordingInjector())
    let requests = PairingRequests()
    host.onPairingRequest = { requests.add($0) }
    let (hostSide, viewerSide) = LoopbackTransport.pair()
    let viewer = RemoteViewer(deviceName: "Test iPad", connection: viewerSide, trust: knownHost())
    let probe = ViewerProbe()
    probe.attach(viewer)
    host.accept(hostSide)
    viewer.start()
    #expect(await waitUntil { probe.frames.count >= 5 })
    #expect(requests.first == nil)
    viewer.close()
  }

  @Test func recoversFromPacketLoss() async {
    let trust = MemoryTrustStore(["loopback-viewer": "Test iPad"])
    let host = makeHost(trust: trust, injector: RecordingInjector())
    let (hostSide, viewerSide) = LoopbackTransport.pair(datagramLoss: 0.02)
    let viewer = RemoteViewer(deviceName: "Test iPad", connection: viewerSide, trust: knownHost())
    let probe = ViewerProbe()
    probe.attach(viewer)
    host.accept(hostSide)
    viewer.start()
    // Losses cost frames until the next keyframe, but the stream keeps going.
    #expect(await waitUntil(15) { probe.frames.count >= 40 })
    viewer.close()
  }

  @Test func parityRepairsMostLosses() async {
    let trust = MemoryTrustStore(["loopback-viewer": "Test iPad"])
    let host = makeHost(trust: trust, injector: RecordingInjector())
    let (hostSide, viewerSide) = LoopbackTransport.pair(datagramLoss: 0.05)
    let viewer = RemoteViewer(deviceName: "Test iPad", connection: viewerSide, trust: knownHost())
    let probe = ViewerProbe()
    probe.attach(viewer)
    let stats = StatsProbe()
    viewer.onStats = { stats.add($0) }
    host.accept(hostSide)
    viewer.start()
    #expect(await waitUntil(15) { probe.frames.count >= 120 })
    let last = stats.last
    viewer.close()
    // 5% of datagrams lost both ways: parity rebuilds frames, and few are lost outright.
    #expect((last?.repairedFrames ?? 0) > 0)
    #expect((last?.lostFrames ?? 99) <= 3)
  }

  @Test func viewerMovesToAnotherLinkWithoutRestartingTheStream() async {
    let trust = MemoryTrustStore(["loopback-viewer": "Test iPad"])
    let sources = Counter()
    let host = RemoteHost(
      configuration: .init(deviceName: "Test Mac", fps: 60),
      trust: trust, injector: RecordingInjector(),
      makeSource: {
        sources.increment()
        return SyntheticSource(width: 640, height: 360)
      })
    host.links = { HostLinks(port: 1, addresses: ["fe80::1"]) }
    let (wifiHost, wifiViewer) = LoopbackTransport.pair()
    let viewer = RemoteViewer(deviceName: "Test iPad", connection: wifiViewer, trust: knownHost())
    let probe = ViewerProbe()
    probe.attach(viewer)
    let links = Counter()
    viewer.onLinks = { _ in links.increment() }
    host.accept(wifiHost)
    viewer.start()
    #expect(await waitUntil { probe.frames.count >= 10 })
    #expect(links.value == 1)
    let (cableHost, cableViewer) = LoopbackTransport.pair()
    host.accept(cableHost)
    viewer.move(to: [cableViewer])
    let stats = StatsProbe()
    viewer.onStats = { stats.add($0) }
    let before = probe.frames.count
    #expect(await waitUntil { probe.frames.count >= before + 30 })
    #expect(sources.value == 1)
    // Control messages travel on the new link too: pings come back, and the stream is announced there.
    #expect(await waitUntil(5) { stats.last?.roundTrip != nil })
    #expect(probe.lock.withLock { probe.states.filter { if case .streaming = $0 { true } else { false } }.count } >= 1)
    #expect(!probe.lock.withLock { probe.states.contains { if case .closed = $0 { true } else { false } } })
    viewer.close()
  }

  @Test func resendsRepairWhatParityCannot() async {
    let trust = MemoryTrustStore(["loopback-viewer": "Test iPad"])
    let host = makeHost(trust: trust, injector: RecordingInjector())
    let (hostSide, viewerSide) = LoopbackTransport.pair(datagramLoss: 0.3)
    let viewer = RemoteViewer(deviceName: "Test iPad", connection: viewerSide, trust: knownHost())
    let probe = ViewerProbe()
    probe.attach(viewer)
    let stats = StatsProbe()
    viewer.onStats = { stats.add($0) }
    host.accept(hostSide)
    viewer.start()
    // 30% of datagrams lost, beyond what parity covers: frames come together from resends (random loss, so wait
    // for the first rather than look at one moment).
    #expect(await waitUntil(15) { probe.frames.count >= 120 && (stats.last?.resentFrames ?? 0) > 0 })
    let last = stats.last
    viewer.close()
    #expect((last?.lostFrames ?? 99) <= 3)
  }

  /// A host whose viewer reconnects on a fresh loopback link each time, counting capture sources.
  func resumableSession() -> (RemoteHost, RemoteViewer, ViewerProbe, Counter, any Connection) {
    let trust = MemoryTrustStore(["loopback-viewer": "Test iPad"])
    let sources = Counter()
    let host = RemoteHost(
      configuration: .init(deviceName: "Test Mac", fps: 60),
      trust: trust, injector: RecordingInjector(),
      makeSource: {
        sources.increment()
        return SyntheticSource(width: 640, height: 360)
      })
    let (hostSide, viewerSide) = LoopbackTransport.pair()
    let viewer = RemoteViewer(deviceName: "Test iPad", connection: viewerSide, trust: knownHost())
    viewer.reconnect = {
      let (h, v) = LoopbackTransport.pair()
      host.accept(h)
      return v
    }
    let probe = ViewerProbe()
    probe.attach(viewer)
    host.accept(hostSide)
    viewer.start()
    return (host, viewer, probe, sources, viewerSide)
  }

  @Test func viewerComesBackWhenItsLinkFails() async {
    let (_, viewer, probe, sources, link) = resumableSession()
    #expect(await waitUntil { probe.frames.count >= 10 })
    LoopbackTransport.fail(link)
    let before = probe.frames.count
    #expect(await waitUntil { probe.frames.count >= before + 30 })
    #expect(sources.value == 1)
    #expect(!probe.lock.withLock { probe.states.contains { if case .closed = $0 { true } else { false } } })
    viewer.close()
  }

  @Test func viewerComesBackWhenItsLinkGoesSilent() async {
    let (_, viewer, probe, sources, link) = resumableSession()
    #expect(await waitUntil { probe.frames.count >= 10 })
    LoopbackTransport.cut(link)
    let before = probe.frames.count
    #expect(await waitUntil(8) { probe.frames.count >= before + 30 })
    #expect(sources.value == 1)
    viewer.close()
  }

  @Test func deniedViewerIsClosed() async {
    let host = makeHost(trust: MemoryTrustStore(), injector: RecordingInjector())
    host.onPairingRequest = { $0.deny() }
    let (hostSide, viewerSide) = LoopbackTransport.pair()
    let viewer = RemoteViewer(deviceName: "Stranger", connection: viewerSide, trust: knownHost())
    let probe = ViewerProbe()
    probe.attach(viewer)
    host.accept(hostSide)
    viewer.start()
    #expect(await waitUntil { probe.lock.withLock { probe.states.contains { if case .closed = $0 { true } else { false } } } })
    #expect(probe.frames.isEmpty)
  }

  @Test func streamsOverQUIC() async throws {
    let hostLabel = "dev.v57.remote.test.host.\(UUID().uuidString)"
    let viewerLabel = "dev.v57.remote.test.viewer.\(UUID().uuidString)"
    defer {
      DeviceIdentity.delete(label: hostLabel)
      DeviceIdentity.delete(label: viewerLabel)
    }
    let hostIdentity = try DeviceIdentity.create(label: hostLabel, name: "Test Mac")
    let viewerIdentity = try DeviceIdentity.create(label: viewerLabel, name: "Test iPad")
    #expect(hostIdentity.fingerprint != viewerIdentity.fingerprint)

    let host = makeHost(
      trust: MemoryTrustStore([viewerIdentity.fingerprint: "Test iPad"]), injector: RecordingInjector())
    let listener = QUICListener(identity: hostIdentity, serviceName: nil)
    try listener.start { host.accept($0) }
    #expect(await waitUntil { listener.port != nil })
    let port = try #require(listener.port)

    let connection = QUICTransport.connect(
      to: .hostPort(host: NWEndpoint.Host(ProcessInfo.processInfo.environment["REMOTE_TEST_HOST"] ?? "127.0.0.1"), port: NWEndpoint.Port(rawValue: port)!), identity: viewerIdentity)
    let viewer = RemoteViewer(
      deviceName: "Test iPad", connection: connection, trust: MemoryTrustStore([hostIdentity.fingerprint: "Test Mac"]))
    let probe = ViewerProbe()
    probe.attach(viewer)
    viewer.start()
    #expect(await waitUntil(15) { probe.frames.count >= 30 })
    viewer.close()
    listener.stop()
  }
}

final class PairingRequests: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: [RemoteHost.PairingRequest] = []
  func add(_ r: RemoteHost.PairingRequest) { lock.withLock { stored.append(r) } }
  var first: RemoteHost.PairingRequest? { lock.withLock { stored.first } }
  var all: [RemoteHost.PairingRequest] { lock.withLock { stored } }
}

/// A host for a real device to connect to, for diagnosing networks: `REMOTE_TEST_SERVE=<seconds>` shares the test
/// pattern on UDP 47991 and approves any viewer.
@Suite struct ServeForDevice {
  @Test(.enabled(if: ProcessInfo.processInfo.environment["REMOTE_TEST_SERVE"] != nil))
  func serve() async throws {
    let label = "dev.v57.remote.test.serve"
    defer { DeviceIdentity.delete(label: label) }
    let identity = try DeviceIdentity.loadOrCreate(label: label, name: "Test host")
    let host = RemoteHost(
      configuration: .init(deviceName: "Test host", fps: 30),
      trust: MemoryTrustStore(), injector: RecordingInjector(), makeSource: { SyntheticSource() })
    host.onPairingRequest = { $0.approve() }
    host.onStateChange = { print("SERVE state:", $0) }
    let listener = QUICListener(identity: identity, serviceName: nil, port: 47_991)
    try listener.start { host.accept($0) }
    let seconds = Double(ProcessInfo.processInfo.environment["REMOTE_TEST_SERVE"] ?? "") ?? 30
    try await Task.sleep(for: .seconds(seconds))
    listener.stop()
  }
}

@Suite struct IdentityTests {
  @Test func loadsTheIdentityItCreated() throws {
    let label = "dev.v57.remote.test.identity"
    defer { DeviceIdentity.delete(label: label) }
    let created = try DeviceIdentity.create(label: label, name: "Test identity")
    #expect(try DeviceIdentity.loadOrCreate(label: label, name: "Test identity").fingerprint == created.fingerprint)
    DeviceIdentity.delete(label: label)
    #expect(try DeviceIdentity.load(label: label) == nil)
  }
}

/// Viewer-side control of a stream: settings, viewport, windows, and several streams at once.
@Suite(.serialized) struct StreamControlTests {
  final class Sources: @unchecked Sendable {
    let lock = NSLock()
    var made: [UInt32: [SyntheticSource]] = [:]
    func add(_ id: UInt32, _ s: SyntheticSource) { lock.withLock { made[id, default: []].append(s) } }
    func all(_ id: UInt32) -> [SyntheticSource] { lock.withLock { made[id] ?? [] } }
  }

  /// A host whose viewer may pick window 1 (640×360) or 2 (320×240); the default is window 0 (640×360).
  func makeHost(sources: Sources, maxViewers: Int = 4) -> RemoteHost {
    var configuration = RemoteHost.Configuration(deviceName: "Test Mac", fps: 60)
    configuration.maxViewers = maxViewers
    let host = RemoteHost(
      configuration: configuration,
      trust: MemoryTrustStore(["loopback-viewer": "Test iPad"]), injector: RecordingInjector(),
      makeSource: {
        let s = SyntheticSource(width: 640, height: 360)
        sources.add(0, s)
        return s
      })
    host.windowSources = .init(
      list: {
        [
          WindowInfo(id: 1, app: "Notes", title: "One", width: 640, height: 360),
          WindowInfo(id: 2, app: "Notes", title: "Two", width: 320, height: 240),
        ]
      },
      make: { id in
        guard id == 1 || id == 2 else { return nil }
        let s = id == 1 ? SyntheticSource(width: 640, height: 360) : SyntheticSource(width: 320, height: 240)
        sources.add(id, s)
        return s
      })
    return host
  }

  func connect(_ host: RemoteHost, window: UInt32 = 0, fingerprint: String = "loopback-viewer")
    -> (RemoteViewer, ViewerProbe)
  {
    let (h, v) = LoopbackTransport.pair(viewerFingerprint: fingerprint)
    let viewer = RemoteViewer(deviceName: "Test iPad", connection: v, trust: knownHost(), window: window)
    let probe = ViewerProbe()
    probe.attach(viewer)
    host.accept(h)
    viewer.start()
    return (viewer, probe)
  }

  @Test func viewerSettingsChangeTheStream() async {
    let sources = Sources()
    let host = makeHost(sources: sources)
    let (viewer, probe) = connect(host)
    #expect(await waitUntil { probe.frames.count >= 10 })
    viewer.setSettings(StreamSettings(maxDimension: 1280, maxBitrate: 3_000_000, fps: 30, codec: .h264))
    #expect(await waitUntil { probe.lastInfo?.codec == .h264 && probe.lastInfo?.fps == 30 })
    #expect(probe.lastInfo?.bitrate == 3_000_000)
    #expect(sources.all(0).first?.updates.last?.fps == 30)
    #expect(sources.all(0).first?.updates.last?.maxDimension == 1280)
    // The new encoder's frames still decode: numbering carries on across encoders.
    let before = probe.frames.count
    #expect(await waitUntil { probe.frames.count >= before + 20 })
    viewer.close()
  }

  /// An iPhone Duo opening or closing, or the window on another display: the capture follows the screen the viewer
  /// shows the stream on, and its own settings still win.
  @Test func viewerScreenChangeResizesTheStream() async {
    let sources = Sources()
    let host = makeHost(sources: sources)
    let (viewer, probe) = connect(host)
    #expect(await waitUntil { probe.frames.count >= 10 })
    viewer.setScreen(maxDimension: 1000)
    #expect(await waitUntil { sources.all(0).first?.updates.last?.maxDimension == 1000 })
    viewer.setScreen(maxDimension: 1500)
    #expect(await waitUntil { sources.all(0).first?.updates.last?.maxDimension == 1500 })
    #expect(viewer.maxDimension == 1500)
    viewer.setSettings(StreamSettings(maxDimension: 1280, maxBitrate: 0, fps: 0, codec: nil))
    #expect(await waitUntil { sources.all(0).first?.updates.last?.maxDimension == 1280 })
    viewer.setScreen(maxDimension: 900)
    let before = probe.frames.count
    #expect(await waitUntil { probe.frames.count >= before + 10 })
    #expect(sources.all(0).first?.updates.last?.maxDimension == 1280)
    viewer.close()
  }

  @Test func viewportCropsAndHidingPauses() async {
    let sources = Sources()
    let host = makeHost(sources: sources)
    let (viewer, probe) = connect(host)
    #expect(await waitUntil { probe.frames.count >= 10 })
    let zoomed = NormalizedRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
    viewer.setViewport(zoomed)
    // The wire carries regions as 16-bit fractions.
    func near(_ r: NormalizedRect?) -> Bool {
      guard let r else { return false }
      return abs(r.x - zoomed.x) + abs(r.y - zoomed.y) + abs(r.width - zoomed.width) + abs(r.height - zoomed.height) < 0.001
    }
    #expect(await waitUntil { near(probe.lock.withLock { probe.regions.last }) })
    #expect(near(sources.all(0).first?.updates.last?.region))
    viewer.setViewport(.none)
    try? await Task.sleep(for: .milliseconds(300))
    let paused = probe.frames.count
    try? await Task.sleep(for: .milliseconds(500))
    #expect(probe.frames.count <= paused + 2)
    viewer.setViewport(.full)
    #expect(await waitUntil { probe.frames.count >= paused + 20 && probe.lock.withLock { probe.regions.last } == .full })
    viewer.close()
  }

  /// A viewer nobody approved yet: it may ask, but it hears no window titles and changes nothing.
  @Test func anUnapprovedViewerGetsNoWindowsAndNoSayOverTheStream() async {
    let sources = Sources()
    let host = makeHost(sources: sources)
    let asked = Counter()
    host.onPairingRequest = { _ in asked.increment() }
    let (viewer, _) = connect(host, fingerprint: "stranger")
    let listed = Counter()
    viewer.onWindows = { _ in listed.increment() }
    #expect(await waitUntil { asked.value == 1 })
    viewer.requestWindows()
    viewer.selectWindow(2)
    try? await Task.sleep(for: .milliseconds(300))
    #expect(listed.value == 0)
    #expect(sources.all(2).isEmpty)
    viewer.close()
  }

  /// Removing a viewer ends what it has open, and only that: another viewer stays.
  @Test func removingAViewerEndsItsSession() async {
    let host = makeHost(sources: Sources())
    let asked = Counter()
    host.onPairingRequest = { _ in asked.increment() }
    let (removed, probe) = connect(host)
    let (other, _) = connect(host, fingerprint: "stranger")
    #expect(await waitUntil(30) { probe.streaming })  // a first stream can take seconds on a busy machine
    #expect(await waitUntil { asked.value == 1 })
    #expect(await waitUntil { host.streamCount == 2 })
    host.disconnect(viewer: "loopback-viewer")
    // At once, not after the few seconds a failed link gets to come back.
    #expect(await waitUntil(1) { host.streamCount == 1 })
    removed.close()
    other.close()
  }

  @Test func viewerListsAndSwitchesWindows() async {
    let sources = Sources()
    let host = makeHost(sources: sources)
    let (viewer, probe) = connect(host, window: 1)
    let listed = Counter()
    viewer.onWindows = { list in if list.map(\.id) == [1, 2] { listed.increment() } }
    #expect(await waitUntil { probe.frames.count >= 10 })
    #expect(probe.lastInfo?.window == 1)
    viewer.requestWindows()
    #expect(await waitUntil { listed.value == 1 })
    viewer.selectWindow(2)
    #expect(await waitUntil { probe.lastInfo?.window == 2 && probe.lastInfo?.sourceWidth == 320 })
    #expect(await waitUntil { probe.lock.withLock { probe.sizes.last } == CGSize(width: 320, height: 240) })
    #expect(sources.all(1).count == 1 && sources.all(2).count == 1)
    viewer.close()
  }

  @Test func oneViewerOpensSeveralStreams() async {
    let sources = Sources()
    let host = makeHost(sources: sources)
    let (first, probe1) = connect(host, window: 1)
    let (second, probe2) = connect(host, window: 2)
    #expect(await waitUntil { probe1.frames.count >= 10 && probe2.frames.count >= 10 })
    #expect(host.streamCount == 2)
    #expect(probe1.lastInfo?.window == 1 && probe2.lastInfo?.window == 2)
    first.close()
    #expect(await waitUntil { host.streamCount == 1 })
    let before = probe2.frames.count
    #expect(await waitUntil { probe2.frames.count >= before + 10 })
    second.close()
  }

  /// A host that serves one viewer (`maxViewers` 1) lets the next ask, and turns it away if the user lets it in while the
  /// first watches: the place belongs to the one approved.
  @Test func anotherViewerIsTurnedAway() async throws {
    let sources = Sources()
    let host = makeHost(sources: sources, maxViewers: 1)
    let requests = PairingRequests()
    host.onPairingRequest = { requests.add($0) }
    let (first, probe1) = connect(host)
    #expect(await waitUntil { probe1.frames.count >= 5 })
    let (stranger, probe2) = connect(host, fingerprint: "someone-else")
    #expect(await waitUntil { requests.first != nil })
    #expect(!probe2.closed)
    try #require(requests.first).approve()
    #expect(await waitUntil { probe2.closed })
    #expect(await waitUntil { host.streamCount == 1 })
    #expect(probe1.frames.count >= 5)
    first.close()
    stranger.close()
  }
}
