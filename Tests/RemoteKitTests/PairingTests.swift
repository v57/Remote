import Foundation
import Testing
@testable import RemoteCapture
@testable import RemoteCore
@testable import RemoteInput
@testable import RemoteKit
@testable import RemoteTransport

/// Someone answering as the host: records what it hears and says what a test tells it to.
final class FakeHost: @unchecked Sendable {
  let connection: any Connection
  private let lock = NSLock()
  private var received: [Data] = []

  init(_ connection: any Connection) {
    self.connection = connection
    connection.start { [self] event in
      if case .message(let data) = event { lock.withLock { received.append(data) } }
    }
  }

  var messages: [ControlMessage] { lock.withLock { received.compactMap { try? ControlMessage(decoding: $0) } } }
  var rawBytes: Data { lock.withLock { received.reduce(Data(), +) } }
  var hello: Hello? {
    messages.lazy.compactMap { if case .hello(let hello) = $0 { hello } else { nil } }.first
  }
  func say(_ message: ControlMessage) { connection.sendMessage(message.encoded()) }
}

/// The viewer's side of pairing: it checks which host it reached (Ideas/Security/design.md, R1).
@Suite(.serialized) struct HostPinTests {
  func makeHost(trust: TrustStore = MemoryTrustStore(), token: String? = nil) -> RemoteHost {
    var configuration = RemoteHost.Configuration(deviceName: "Test Mac", fps: 60)
    configuration.agentToken = token
    return RemoteHost(
      configuration: configuration, trust: trust, injector: RecordingInjector(),
      makeSource: { SyntheticSource(width: 640, height: 360) })
  }

  /// The attack: answer for a name or address, say "approved" with no code shown, and draw a fake desktop.
  @Test func anApprovalFromAnUnknownHostCountsForNothing() async throws {
    let (fakeSide, viewerSide) = LoopbackTransport.pair()
    let fake = FakeHost(fakeSide)
    let viewer = RemoteViewer(deviceName: "Test iPad", connection: viewerSide, trust: MemoryTrustStore(), hostKey: "mac.local")
    let probe = ViewerProbe()
    probe.attach(viewer)
    viewer.start()
    #expect(await waitUntil { fake.hello != nil })
    #expect(fake.hello?.needsCode == true)
    fake.say(.pairing(.approved(tokenProof: Data())))
    fake.say(.streamStarted(StreamInfo(codec: .h264, width: 640, height: 360, fps: 60, bitrate: 1_000_000)))
    fake.say(.windows([WindowInfo(id: 1, app: "Fake", title: "Fake", width: 1, height: 1)]))
    let listed = Counter()
    viewer.onWindows = { _ in listed.increment() }
    try await Task.sleep(for: .milliseconds(300))
    #expect(!probe.streaming)
    #expect(listed.value == 0)
    #expect(probe.lock.withLock { !probe.states.contains(.waitingForStream) })
    viewer.send(.text("my password"))
    try await Task.sleep(for: .milliseconds(100))
    #expect(!fake.messages.contains { if case .input = $0 { true } else { false } })
    viewer.close()
  }

  /// A new host shows a code on the viewer too; it takes the user's word on both sides to start.
  @Test func aNewHostStartsOnlyOnceTheViewerConfirmsTheCode() async throws {
    let host = makeHost()
    let requests = PairingRequests()
    host.onPairingRequest = { requests.add($0) }
    let (hostSide, viewerSide) = LoopbackTransport.pair()
    let pins = MemoryTrustStore()
    let viewer = RemoteViewer(deviceName: "Test iPad", connection: viewerSide, trust: pins, hostKey: "mac.local")
    let probe = ViewerProbe()
    probe.attach(viewer)
    host.accept(hostSide)
    viewer.start()
    #expect(await waitUntil { requests.first != nil })
    let request = try #require(requests.first)
    request.approve()
    #expect(await waitUntil { probe.last == .pairing(code: request.code, hostVerified: false) })
    try await Task.sleep(for: .milliseconds(300))
    // Approved on the host, but nothing flows and nothing counts until the viewer says the codes match.
    #expect(probe.frames.isEmpty)
    #expect(!probe.streaming)
    #expect(pins.entries.isEmpty)
    viewer.confirmHost()
    #expect(await waitUntil { probe.frames.count >= 5 })
    #expect(pins.check(host: "loopback-host", at: "mac.local") == .verified)
    viewer.close()
  }

  /// The user says the codes differ: the session ends and nothing is pinned.
  @Test func aRejectedCodeEndsTheSession() async throws {
    let host = makeHost()
    let requests = PairingRequests()
    host.onPairingRequest = { requests.add($0) }
    let (hostSide, viewerSide) = LoopbackTransport.pair()
    let pins = MemoryTrustStore()
    let viewer = RemoteViewer(deviceName: "Test iPad", connection: viewerSide, trust: pins, hostKey: "mac.local")
    let probe = ViewerProbe()
    probe.attach(viewer)
    host.accept(hostSide)
    viewer.start()
    #expect(await waitUntil { probe.lock.withLock { !probe.pairingCodes.isEmpty } })
    viewer.rejectHost()
    #expect(await waitUntil { probe.closed })
    #expect(pins.entries.isEmpty)
  }

  /// Someone else's certificate at a pinned endpoint: nothing goes out, and the message says why.
  @Test func aChangedHostKeyStopsTheConnection() async throws {
    let (fakeSide, viewerSide) = LoopbackTransport.pair(hostFingerprint: "someone-else")
    let fake = FakeHost(fakeSide)
    let pins = MemoryTrustStore()
    pins.pin(host: "loopback-host", name: "Test Mac", at: "mac.local")
    let viewer = RemoteViewer(deviceName: "Test iPad", connection: viewerSide, trust: pins, hostKey: "mac.local")
    viewer.token = "secret"
    let probe = ViewerProbe()
    probe.attach(viewer)
    viewer.start()
    #expect(await waitUntil { probe.closed })
    guard case .closed(let reason) = probe.last else { throw CancellationError() }
    #expect(reason?.contains("identity changed") == true)
    #expect(viewer.hostKeyChanged)
    try await Task.sleep(for: .milliseconds(100))
    #expect(fake.messages.isEmpty)
    // Forgetting it, once the user knows why, starts over with a code.
    viewer.forgetHost()
    #expect(pins.check(host: "someone-else", at: "mac.local") == .new)
  }

  /// A host the user verified at another address is still that host, and gets pinned here too.
  @Test func aKnownHostAtANewAddressIsVerified() async {
    let pins = MemoryTrustStore()
    pins.pin(host: "loopback-host", name: "Test Mac", at: "192.168.1.20:47990")
    let host = makeHost(trust: MemoryTrustStore(["loopback-viewer": "Test iPad"]))
    let (hostSide, viewerSide) = LoopbackTransport.pair()
    let viewer = RemoteViewer(deviceName: "Test iPad", connection: viewerSide, trust: pins, hostKey: "192.168.1.31:47990")
    let probe = ViewerProbe()
    probe.attach(viewer)
    host.accept(hostSide)
    viewer.start()
    #expect(await waitUntil { probe.frames.count >= 1 })
    #expect(pins.entry("loopback-host")?.endpoints.contains("192.168.1.31:47990") == true)
    viewer.close()
  }

  /// The token proves itself both ways over the certificates: it never travels, so whoever answers can't use it.
  @Test func theAgentTokenNeverLeavesTheViewer() async throws {
    let (fakeSide, viewerSide) = LoopbackTransport.pair()
    let fake = FakeHost(fakeSide)
    let viewer = RemoteViewer(deviceName: "Agent", connection: viewerSide, trust: MemoryTrustStore())
    viewer.token = "correct-horse-battery"
    let probe = ViewerProbe()
    probe.attach(viewer)
    viewer.start()
    #expect(await waitUntil { fake.hello != nil })
    #expect(fake.rawBytes.range(of: Data("correct-horse-battery".utf8)) == nil)
    let proof = try #require(fake.hello?.tokenProof)
    #expect(!proof.isEmpty)
    // Proof for another pair of devices is worth nothing: an answer that doesn't know the token verifies nothing.
    fake.say(.pairing(.approved(tokenProof: proof)))
    try await Task.sleep(for: .milliseconds(200))
    #expect(probe.lock.withLock { !probe.states.contains(.waitingForStream) })
    viewer.close()
  }

  /// The real host knows the token: no code on either side, and neither store learns anything.
  @Test func hostAndViewerSharingATokenNeedNoCode() async {
    let requests = PairingRequests()
    let host = makeHost(token: "correct-horse-battery")
    host.onPairingRequest = { requests.add($0) }
    let (hostSide, viewerSide) = LoopbackTransport.pair()
    let pins = MemoryTrustStore()
    let viewer = RemoteViewer(deviceName: "Agent", connection: viewerSide, trust: pins)
    viewer.token = "correct-horse-battery"
    let probe = ViewerProbe()
    probe.attach(viewer)
    host.accept(hostSide)
    viewer.start()
    #expect(await waitUntil { probe.frames.count >= 1 })
    #expect(requests.first == nil)
    #expect(pins.entries.isEmpty)
    viewer.close()
  }

  /// A wrong token gets the ordinary pairing: the host asks the user, and approves nothing by itself.
  @Test func aWrongTokenIsAskedAbout() async {
    let requests = PairingRequests()
    let host = makeHost(token: "correct-horse-battery")
    host.onPairingRequest = { requests.add($0) }
    let (hostSide, viewerSide) = LoopbackTransport.pair()
    let viewer = RemoteViewer(deviceName: "Agent", connection: viewerSide, trust: MemoryTrustStore())
    viewer.token = "wrong"
    let probe = ViewerProbe()
    probe.attach(viewer)
    host.accept(hostSide)
    viewer.start()
    #expect(await waitUntil { requests.first != nil })
    #expect(probe.frames.isEmpty)
    viewer.close()
  }
}
