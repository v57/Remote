import CryptoKit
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
    fake.say(.pairing(.approved(grant: .fullControl, tokenProof: Data())))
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
    defer { host.disconnect() }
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
    defer { host.disconnect() }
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
    defer { host.disconnect() }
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
    fake.say(.pairing(.approved(grant: .fullControl, tokenProof: proof)))
    try await Task.sleep(for: .milliseconds(200))
    #expect(probe.lock.withLock { !probe.states.contains(.waitingForStream) })
    viewer.close()
  }

  /// The real host knows the token: no code on either side, and neither store learns anything.
  @Test func hostAndViewerSharingATokenNeedNoCode() async {
    let requests = PairingRequests()
    let host = makeHost(token: "correct-horse-battery")
    defer { host.disconnect() }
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
    defer { host.disconnect() }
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

/// Someone connecting as a viewer, over a raw link: records what the host says.
final class FakeViewer: @unchecked Sendable {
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
  func say(_ message: ControlMessage) { connection.sendMessage(message.encoded()) }
  func hello(commitment: Data) -> ControlMessage {
    .hello(Hello(role: .viewer, deviceName: "Fake", codecs: [.h264], streamID: 1, needsCode: true, commitment: commitment))
  }
}

/// A vault's device keys for a test: real P-256 signatures, and a list of the user's devices.
final class TestDeviceKeys: DeviceKeys, @unchecked Sendable {
  let key = P256.Signing.PrivateKey()
  var devices: [Data] = []

  init() { devices = [key.publicKey.rawRepresentation] }

  func sign(_ message: Data) -> DeviceProof? {
    guard let signature = try? key.signature(for: message) else { return nil }
    return DeviceProof(publicKey: key.publicKey.rawRepresentation, signature: signature.rawRepresentation)
  }

  func verify(_ proof: DeviceProof, of message: Data) -> Bool {
    guard devices.contains(proof.publicKey), let key = try? P256.Signing.PublicKey(rawRepresentation: proof.publicKey),
      let signature = try? P256.Signing.ECDSASignature(rawRepresentation: proof.signature)
    else { return false }
    return key.isValidSignature(signature, for: message)
  }
}

/// The code can't be matched by generating certificates (Ideas/Security/design.md, R2): each side is fixed before it
/// sees the other's nonce.
@Suite(.serialized) struct CommitmentTests {
  func makeHost(deviceKeys: (any DeviceKeys)? = nil) -> (RemoteHost, PairingRequests) {
    let host = RemoteHost(
      configuration: .init(deviceName: "Test Mac", fps: 60), trust: MemoryTrustStore(), injector: RecordingInjector(),
      makeSource: { SyntheticSource(width: 640, height: 360) })
    host.deviceKeys = deviceKeys
    let requests = PairingRequests()
    host.onPairingRequest = { requests.add($0) }
    return (host, requests)
  }

  /// The old code hung on the two certificates alone, so an attacker tried certificates until they matched, ahead of
  /// time. Now the same two certificates give another code every time.
  @Test func theCodeChangesWithEachPairing() {
    let codes = (0..<20).map { _ in
      PairingCode.make(viewerNonce: PairingCode.nonce(), hostNonce: PairingCode.nonce(), viewer: "v", host: "h")
    }
    #expect(Set(codes).count > 15)
    #expect(codes.allSatisfy { $0.count == 6 && $0.allSatisfy(\.isNumber) })
    let (a, b) = (PairingCode.nonce(), PairingCode.nonce())
    let same = PairingCode.make(viewerNonce: a, hostNonce: b, viewer: "v", host: "h")
    #expect(PairingCode.make(viewerNonce: a, hostNonce: b, viewer: "v", host: "h") == same)
    #expect(a != b)
  }

  /// A host goes first with nothing: it says nothing about its nonce until the viewer showed one that matches the
  /// viewer's commitment, and the user sees no request before that.
  @Test func theHostRevealsOnlyAfterTheViewerDid() async throws {
    let (host, requests) = makeHost()
    defer { host.disconnect() }
    let (hostSide, viewerSide) = LoopbackTransport.pair()
    let fake = FakeViewer(viewerSide)
    host.accept(hostSide)
    let nonce = PairingCode.nonce()
    fake.say(fake.hello(commitment: PairingCode.commitment(side: .viewer, fingerprint: "loopback-viewer", nonce: nonce)))
    let commit = await waitUntil { fake.messages.contains { if case .pairing(.commit) = $0 { true } else { false } } }
    #expect(commit)
    try await Task.sleep(for: .milliseconds(100))
    #expect(!fake.messages.contains { if case .pairing(.reveal) = $0 { true } else { false } })
    #expect(requests.first == nil)
    fake.say(.pairing(.reveal(nonce)))
    #expect(await waitUntil { fake.messages.contains { if case .pairing(.reveal) = $0 { true } else { false } } })
    #expect(await waitUntil { requests.first != nil })
  }

  /// The host's nonce is out: a viewer that now wants another of its own (to aim at a code) gets closed, with no code
  /// on the host's screen.
  @Test func aViewerCantChangeItsNonce() async throws {
    let (host, requests) = makeHost()
    defer { host.disconnect() }
    let (hostSide, viewerSide) = LoopbackTransport.pair()
    let fake = FakeViewer(viewerSide)
    host.accept(hostSide)
    fake.say(
      fake.hello(
        commitment: PairingCode.commitment(side: .viewer, fingerprint: "loopback-viewer", nonce: PairingCode.nonce())))
    #expect(await waitUntil { fake.messages.contains { if case .pairing(.commit) = $0 { true } else { false } } })
    fake.say(.pairing(.reveal(PairingCode.nonce())))
    try await Task.sleep(for: .milliseconds(200))
    #expect(!fake.messages.contains { if case .pairing(.reveal) = $0 { true } else { false } })
    #expect(requests.first == nil)
  }

  /// Likewise for a host: its nonce has to be the one it committed to before it saw the viewer's.
  @Test func aHostCantChangeItsNonce() async throws {
    let (fakeSide, viewerSide) = LoopbackTransport.pair()
    let fake = FakeHost(fakeSide)
    let viewer = RemoteViewer(deviceName: "Test iPad", connection: viewerSide, trust: MemoryTrustStore())
    let probe = ViewerProbe()
    probe.attach(viewer)
    viewer.start()
    #expect(await waitUntil { fake.hello != nil })
    fake.say(
      .pairing(.commit(PairingCode.commitment(side: .host, fingerprint: "loopback-host", nonce: PairingCode.nonce()))))
    #expect(await waitUntil { fake.messages.contains { if case .pairing(.reveal) = $0 { true } else { false } } })
    fake.say(.pairing(.reveal(PairingCode.nonce())))
    #expect(await waitUntil { probe.closed })
    #expect(probe.lock.withLock { probe.pairingCodes.isEmpty })
  }

  /// A device in the middle that only passes things along: the commitments cover each side's own certificate, which
  /// isn't what the other side sees, so it gets no further than the first reveal.
  @Test func aRelayedPairingStops() async throws {
    let (host, requests) = makeHost()
    defer { host.disconnect() }
    let (hostSide, relayToHost) = LoopbackTransport.pair(viewerFingerprint: "attacker-as-viewer")
    let (relayToViewer, viewerSide) = LoopbackTransport.pair(hostFingerprint: "attacker-as-host")
    relayToHost.start { event in
      if case .message(let data) = event { relayToViewer.sendMessage(data) }
    }
    relayToViewer.start { event in
      if case .message(let data) = event { relayToHost.sendMessage(data) }
    }
    let viewer = RemoteViewer(deviceName: "Test iPad", connection: viewerSide, trust: MemoryTrustStore())
    let probe = ViewerProbe()
    probe.attach(viewer)
    host.accept(hostSide)
    viewer.start()
    try await Task.sleep(for: .milliseconds(400))
    #expect(requests.first == nil)
    #expect(probe.lock.withLock { probe.pairingCodes.isEmpty })
    viewer.close()
  }

  /// A device in the middle that plays each side properly, with a certificate of its own on each: it finishes with
  /// the host first, so it knows the host's code, and still can't aim the viewer's at it: the viewer's nonce comes after
  /// its own commitment. The screens show different codes (one chance in a million that they don't).
  @Test func aDeviceInTheMiddleShowsDifferentCodes() async throws {
    let (host, requests) = makeHost()
    defer { host.disconnect() }
    let (hostSide, asViewer) = LoopbackTransport.pair(viewerFingerprint: "attacker-as-viewer")
    let toHost = FakeViewer(asViewer)
    host.accept(hostSide)
    let mine = PairingCode.nonce()
    toHost.say(toHost.hello(commitment: PairingCode.commitment(side: .viewer, fingerprint: "attacker-as-viewer", nonce: mine)))
    #expect(await waitUntil { toHost.messages.contains { if case .pairing(.commit) = $0 { true } else { false } } })
    toHost.say(.pairing(.reveal(mine)))
    #expect(await waitUntil { requests.first != nil })
    let hostCode = try #require(requests.first?.code)

    let (asHost, viewerSide) = LoopbackTransport.pair(hostFingerprint: "attacker-as-host")
    let toViewer = FakeHost(asHost)
    let viewer = RemoteViewer(deviceName: "Test iPad", connection: viewerSide, trust: MemoryTrustStore())
    let probe = ViewerProbe()
    probe.attach(viewer)
    viewer.start()
    #expect(await waitUntil { toViewer.hello != nil })
    let forViewer = PairingCode.nonce()
    toViewer.say(.pairing(.commit(PairingCode.commitment(side: .host, fingerprint: "attacker-as-host", nonce: forViewer))))
    #expect(await waitUntil { toViewer.messages.contains { if case .pairing(.reveal) = $0 { true } else { false } } })
    toViewer.say(.pairing(.reveal(forViewer)))
    #expect(await waitUntil { probe.lock.withLock { !probe.pairingCodes.isEmpty } })
    #expect(probe.lock.withLock { probe.pairingCodes.first } != hostCode)
    viewer.close()
  }

  /// Two of the user's devices: each signs the session's certificates with its device key, and no code is shown.
  @Test func devicesSharingAVaultNeedNoCode() async {
    let keys = TestDeviceKeys()
    let other = TestDeviceKeys()
    keys.devices.append(other.key.publicKey.rawRepresentation)
    other.devices.append(keys.key.publicKey.rawRepresentation)
    let (host, requests) = makeHost(deviceKeys: keys)
    defer { host.disconnect() }
    let (hostSide, viewerSide) = LoopbackTransport.pair()
    let pins = MemoryTrustStore()
    let viewer = RemoteViewer(deviceName: "Test iPad", connection: viewerSide, trust: pins, hostKey: "mac.local")
    viewer.deviceKeys = other
    let probe = ViewerProbe()
    probe.attach(viewer)
    host.accept(hostSide)
    viewer.start()
    #expect(await waitUntil { probe.frames.count >= 1 })
    #expect(requests.first == nil)
    #expect(probe.lock.withLock { probe.pairingCodes.isEmpty })
    #expect(pins.check(host: "loopback-host", at: "mac.local") == .verified)
    viewer.close()
  }

  /// A key this vault doesn't list, however well it signs, gets the ordinary pairing.
  @Test func aDeviceKeyFromElsewhereGetsACode() async {
    let (host, requests) = makeHost(deviceKeys: TestDeviceKeys())
    defer { host.disconnect() }
    let (hostSide, viewerSide) = LoopbackTransport.pair()
    let viewer = RemoteViewer(deviceName: "Stranger", connection: viewerSide, trust: MemoryTrustStore())
    viewer.deviceKeys = TestDeviceKeys()
    host.accept(hostSide)
    viewer.start()
    #expect(await waitUntil { requests.first != nil })
    viewer.close()
  }

  /// A host's approval that the viewer can't verify (the viewer's vault doesn't list the host's key yet) falls back
  /// to a code instead of being believed.
  @Test func aHostProofThisVaultDoesntKnowFallsBackToACode() async {
    let hostKeys = TestDeviceKeys()
    let viewerKeys = TestDeviceKeys()
    hostKeys.devices.append(viewerKeys.key.publicKey.rawRepresentation)
    let (host, requests) = makeHost(deviceKeys: hostKeys)
    defer { host.disconnect() }
    let (hostSide, viewerSide) = LoopbackTransport.pair()
    let viewer = RemoteViewer(deviceName: "Test iPad", connection: viewerSide, trust: MemoryTrustStore())
    viewer.deviceKeys = viewerKeys
    let probe = ViewerProbe()
    probe.attach(viewer)
    host.accept(hostSide)
    viewer.start()
    #expect(await waitUntil { requests.first != nil })
    #expect(await waitUntil { probe.lock.withLock { !probe.pairingCodes.isEmpty } })
    #expect(probe.frames.isEmpty)
    viewer.confirmHost()
    #expect(await waitUntil { probe.frames.count >= 1 })
    viewer.close()
  }
}


/// What a viewer may do is the host's to enforce, for every message (Ideas/Security/design.md, R3): these talk to it the
/// way a modified viewer would, sending what the real one holds back.
@Suite(.serialized) struct GrantTests {
  final class Fixture {
    let host: RemoteHost
    let injector = RecordingInjector()
    let trust = MemoryTrustStore()
    let viewer: FakeViewer

    init(grant: Grant, tools: Bool = false, attended: (@Sendable () -> Bool)? = nil) {
      var configuration = RemoteHost.Configuration(deviceName: "Test Mac", fps: 60)
      configuration.hostTools = tools
      host = RemoteHost(
        configuration: configuration, trust: trust, injector: injector,
        makeSource: { SyntheticSource(width: 640, height: 360) })
      host.isAttended = attended
      trust.save(TrustEntry(fingerprint: "loopback-viewer", name: "Fake", grant: grant))
      let (hostSide, viewerSide) = LoopbackTransport.pair()
      viewer = FakeViewer(viewerSide)
      host.accept(hostSide)
      viewer.say(.hello(Hello(role: .viewer, deviceName: "Fake", codecs: [.h264], streamID: 1)))
    }

    // A host left streaming would hold its encoder for the rest of the run.
    deinit { host.disconnect() }

    var bye: String? {
      viewer.messages.lazy.compactMap { if case .bye(let reason) = $0 { reason } else { nil } }.first
    }
    var grantHeard: Grant? {
      viewer.messages.lazy.compactMap { message -> Grant? in
        if case .pairing(.approved(let grant, _)) = message { grant } else { nil }
      }.first
    }
    var hasStream: Bool {
      viewer.messages.contains { if case .streamStarted = $0 { true } else { false } }
    }
    func result(_ id: UInt32) -> JobResult? {
      viewer.messages.lazy.compactMap { if case .jobResult(let r) = $0, r.id == id { r } else { nil } }.first
    }
  }

  @Test func viewOnlyWatchesButNothingItSendsTakesEffect() async throws {
    let f = Fixture(grant: .viewOnly)
    #expect(await waitUntil { f.grantHeard == .viewOnly && f.hasStream })
    f.viewer.say(.input(.pointerMove(x: 0.5, y: 0.5)))
    f.viewer.say(.input(.text("rm -rf")))
    f.viewer.say(.inputMode(.localMouse))
    f.viewer.say(.job(JobRequest(id: 1, command: "click 0.5 0.5")))
    #expect(await waitUntil { f.result(1) != nil })
    #expect(f.result(1)?.ok == false)
    // Still answering, and still nothing went in.
    f.viewer.say(.ping(1))
    #expect(await waitUntil { f.viewer.messages.contains(.pong(1)) })
    #expect(f.injector.events.isEmpty)
    #expect(!f.viewer.messages.contains { if case .inputMode = $0 { true } else { false } })
  }

  @Test func fullControlInjects() async throws {
    let f = Fixture(grant: .fullControl)
    #expect(await waitUntil { f.hasStream })
    f.viewer.say(.input(.pointerMove(x: 0.5, y: 0.5)))
    #expect(await waitUntil { !f.injector.events.isEmpty })
  }

  @Test func jobsWithoutInputCantPostInputOrUseHostTools() async throws {
    let f = Fixture(grant: Grant(view: true, input: false, jobs: true, unattended: true), tools: true)
    #expect(await waitUntil { f.hasStream })
    f.viewer.say(.job(JobRequest(id: 1, command: "click 0.5 0.5")))
    #expect(await waitUntil { f.result(1) != nil })
    #expect(f.result(1)?.ok == false)
    f.viewer.say(.job(JobRequest(id: 2, command: "logs 1")))
    #expect(await waitUntil { f.result(2) != nil })
    #expect(f.result(2)?.ok == false)
    #expect(f.result(2)?.text.contains("may not use host tools") == true)
    #expect(f.injector.events.isEmpty)
    // Jobs that only read still run.
    f.viewer.say(.job(JobRequest(id: 3, command: "mark start")))
    #expect(await waitUntil { f.result(3) != nil })
    #expect(f.result(3)?.ok == true)
  }

  @Test func withoutViewThereIsNoStreamAndNoWindowList() async throws {
    let f = Fixture(grant: Grant(view: false, input: true, jobs: false, unattended: true))
    #expect(await waitUntil { f.grantHeard != nil })
    f.viewer.say(.listWindows)
    f.viewer.say(.ping(2))
    #expect(await waitUntil { f.viewer.messages.contains(.pong(2)) })
    try await Task.sleep(for: .milliseconds(200))
    #expect(!f.hasStream)
    #expect(!f.viewer.messages.contains { if case .windows = $0 { true } else { false } })
  }

  @Test func anExpiredApprovalAsksAgain() async throws {
    let past = UInt64(Date().timeIntervalSince1970) - 10
    let f = Fixture(grant: Grant(view: true, input: true, jobs: true, unattended: true, expires: past))
    let requests = PairingRequests()
    f.host.onPairingRequest = { requests.add($0) }
    #expect(await waitUntil { f.viewer.messages.contains { if case .pairing(.commit) = $0 { true } else { false } } })
    #expect(f.grantHeard == nil)
    #expect(!f.hasStream)
  }

  @Test func aGrantThatRunsOutEndsTheSessionThoughTheViewerSendsNothing() async throws {
    let soon = UInt64(Date().timeIntervalSince1970) + 2
    let f = Fixture(grant: Grant(view: true, input: true, jobs: true, unattended: true, expires: soon))
    #expect(await waitUntil { f.hasStream })
    #expect(await waitUntil(6) { f.bye != nil })
    #expect(await waitUntil { f.host.streamCount == 0 })
  }

  @Test func anAttendedGrantWorksOnlyWhileSomeoneIsThere() async throws {
    // Nobody can tell whether anyone's there: it doesn't work.
    let attended = Grant(view: true, input: true, jobs: true, unattended: false)
    let unknown = Fixture(grant: attended)
    #expect(await waitUntil { unknown.bye != nil })
    #expect(!unknown.hasStream)

    let here = Flag(true)
    let f = Fixture(grant: attended, attended: { here.value })
    #expect(await waitUntil { f.hasStream })
    f.viewer.say(.input(.pointerMove(x: 0.5, y: 0.5)))
    #expect(await waitUntil { !f.injector.events.isEmpty })
    // They leave: the session ends without the viewer doing anything.
    here.value = false
    #expect(await waitUntil(4) { f.bye != nil })
    #expect(await waitUntil { f.host.streamCount == 0 })
  }

  @Test func changingAGrantAppliesAtOnce() async throws {
    let f = Fixture(grant: .fullControl)
    #expect(await waitUntil { f.hasStream })
    f.viewer.say(.input(.pointerMove(x: 0.1, y: 0.1)))
    #expect(await waitUntil { f.injector.events.count == 1 })

    f.host.setGrant(.viewOnly, viewer: "loopback-viewer")
    #expect(await waitUntil { f.viewer.messages.contains(.pairing(.grantChanged(.viewOnly))) })
    #expect(f.trust.entry("loopback-viewer")?.grant == .viewOnly)
    f.viewer.say(.input(.pointerMove(x: 0.2, y: 0.2)))
    f.viewer.say(.ping(3))
    #expect(await waitUntil { f.viewer.messages.contains(.pong(3)) })
    #expect(f.injector.events.count == 1)
  }

  @Test func aRealViewerHearsItsGrantAndHoldsBackInput() async throws {
    let injector = RecordingInjector()
    let trust = MemoryTrustStore()
    trust.save(TrustEntry(fingerprint: "loopback-viewer", name: "Test iPad", grant: .viewOnly))
    let host = RemoteHost(
      configuration: .init(deviceName: "Test Mac", fps: 60), trust: trust, injector: injector,
      makeSource: { SyntheticSource(width: 640, height: 360) })
    defer { host.disconnect() }
    let (hostSide, viewerSide) = LoopbackTransport.pair()
    let viewer = RemoteViewer(deviceName: "Test iPad", connection: viewerSide, trust: knownHost())
    let probe = ViewerProbe()
    probe.attach(viewer)
    host.accept(hostSide)
    viewer.start()
    #expect(await waitUntil { if case .streaming = probe.last { true } else { false } })
    #expect(viewer.grant == .viewOnly)
    viewer.send(.pointerMove(x: 0.5, y: 0.5))
    try await Task.sleep(for: .milliseconds(100))
    #expect(injector.events.isEmpty)
  }

  @Test func theUserPicksTheGrantWhenApproving() async throws {
    let trust = MemoryTrustStore()
    let host = RemoteHost(
      configuration: .init(deviceName: "Test Mac", fps: 60), trust: trust, injector: RecordingInjector(),
      makeSource: { SyntheticSource(width: 640, height: 360) })
    defer { host.disconnect() }
    let requests = PairingRequests()
    host.onPairingRequest = { requests.add($0) }
    let (hostSide, viewerSide) = LoopbackTransport.pair()
    let viewer = RemoteViewer(deviceName: "Test iPad", connection: viewerSide, trust: knownHost())
    host.accept(hostSide)
    viewer.start()
    #expect(await waitUntil { requests.first != nil })
    try #require(requests.first).approve(.viewOnly)
    #expect(await waitUntil { viewer.grant == .viewOnly })
    #expect(trust.entry("loopback-viewer")?.grant == .viewOnly)
  }
}

final class Flag: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: Bool
  init(_ value: Bool) { stored = value }
  var value: Bool {
    get { lock.withLock { stored } }
    set { lock.withLock { stored = newValue } }
  }
}


/// A software signer, as the vault's key is to `SignedTrustStore` on a device without an enclave.
struct TestSigner: TrustSigner {
  let key = P256.Signing.PrivateKey()
  func sign(_ message: Data) -> Data? { try? key.signature(for: message).rawRepresentation }
  func isValid(_ signature: Data, of message: Data) -> Bool {
    guard let signature = try? P256.Signing.ECDSASignature(rawRepresentation: signature) else { return false }
    return key.publicKey.isValidSignature(signature, for: message)
  }
}

/// A process of the user writes to the records (defaults, a JSON file, the vault's store); what it writes must not let
/// anyone in (Ideas/Security/design.md, R4).
@Suite struct SignedTrustTests {
  func file() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("trust-test-\(UUID().uuidString).json")
  }

  @Test func whatThisDeviceSignedCountsAndComesBack() throws {
    let url = file()
    defer { try? FileManager.default.removeItem(at: url) }
    let signer = TestSigner()
    let store = SignedTrustStore(scope: "viewers", signer: signer, records: FileTrustRecords(url: url))
    store.trust("abc", name: "iPad", grant: .viewOnly)
    #expect(store.entry("abc")?.grant == .viewOnly)
    let again = SignedTrustStore(scope: "viewers", signer: signer, records: FileTrustRecords(url: url))
    #expect(again.entry("abc")?.name == "iPad")
    again.revoke("abc")
    #expect(!again.isTrusted("abc"))
  }

  @Test func aForgedEntryInTheFileGrantsNothing() throws {
    let url = file()
    defer { try? FileManager.default.removeItem(at: url) }
    let forged = [
      SignedTrustRecord(entry: TrustEntry(fingerprint: "attacker", name: "My iPad"), signature: Data()),
      SignedTrustRecord(
        entry: TrustEntry(fingerprint: "attacker2", name: "My iPad"),
        signature: TestSigner().sign(Data("anything".utf8))!),
    ]
    try JSONEncoder().encode(forged).write(to: url)
    let store = SignedTrustStore(scope: "viewers", signer: TestSigner(), records: FileTrustRecords(url: url))
    #expect(store.entries.isEmpty)
  }

  @Test func anEditToASignedEntryVoidsIt() throws {
    let records = FileTrustRecords(url: file())
    let signer = TestSigner()
    let store = SignedTrustStore(scope: "viewers", signer: signer, records: records)
    store.trust("abc", name: "iPad", grant: .viewOnly)
    var record = try #require(records.all.first)
    // View only made full control, with the signature kept.
    record.entry.grant = .fullControl
    records.put(record)
    #expect(store.entries.isEmpty)
    // The signature moved to another viewer.
    store.trust("abc", name: "iPad", grant: .viewOnly)
    record = try #require(records.all.first)
    record.entry.fingerprint = "attacker"
    records.put(record)
    #expect(store.entry("attacker") == nil)
  }

  @Test func anEntryFromOneScopeDoesntPassInAnother() throws {
    let records = FileTrustRecords(url: file())
    let signer = TestSigner()
    SignedTrustStore(scope: "hosts", signer: signer, records: records).trust("abc", name: "Mac")
    let viewers = SignedTrustStore(scope: "viewers", signer: signer, records: records)
    #expect(!viewers.isTrusted("abc"))
  }

  @Test func aDeviceThatCantSignRemembersNothing() throws {
    struct Broken: TrustSigner {
      func sign(_ message: Data) -> Data? { nil }
      func isValid(_ signature: Data, of message: Data) -> Bool { false }
    }
    let records = FileTrustRecords(url: file())
    let store = SignedTrustStore(scope: "viewers", signer: Broken(), records: records)
    store.trust("abc", name: "iPad")
    #expect(records.all.isEmpty)
    #expect(!store.isTrusted("abc"))
  }

  @Test func aForgedApprovalStillGetsACode() async throws {
    let url = file()
    defer { try? FileManager.default.removeItem(at: url) }
    let records = FileTrustRecords(url: url)
    records.put(SignedTrustRecord(entry: TrustEntry(fingerprint: "loopback-viewer", name: "Fake"), signature: Data()))
    let trust = SignedTrustStore(scope: "viewers", signer: TestSigner(), records: records)
    let host = RemoteHost(
      configuration: .init(deviceName: "Test Mac", fps: 60), trust: trust, injector: RecordingInjector(),
      makeSource: { SyntheticSource(width: 640, height: 360) })
    defer { host.disconnect() }
    let (hostSide, viewerSide) = LoopbackTransport.pair()
    let fake = FakeViewer(viewerSide)
    host.accept(hostSide)
    fake.say(.hello(Hello(role: .viewer, deviceName: "Fake", codecs: [.h264], streamID: 1)))
    #expect(await waitUntil { fake.messages.contains { if case .pairing(.commit) = $0 { true } else { false } } })
    #expect(!fake.messages.contains { if case .pairing(.approved) = $0 { true } else { false } })
  }
}


/// Anyone on the network can ask: asking must not cost the people already in their place, or put words in a dialog
/// someone is about to click (Ideas/Security/design.md, R5).
@Suite(.serialized) struct PairingQueueTests {
  func makeHost(maxViewers: Int = 4, maxPending: Int = 8, timeout: Double = 120) -> (RemoteHost, PairingRequests, Withdrawn) {
    var configuration = RemoteHost.Configuration(deviceName: "Test Mac", fps: 60)
    configuration.maxViewers = maxViewers
    configuration.maxPending = maxPending
    configuration.pairingTimeout = timeout
    let host = RemoteHost(
      configuration: configuration, trust: MemoryTrustStore(), injector: RecordingInjector(),
      makeSource: { SyntheticSource(width: 640, height: 360) })
    let requests = PairingRequests()
    let withdrawn = Withdrawn()
    host.onPairingRequest = { requests.add($0) }
    host.onPairingWithdrawn = { withdrawn.add($0) }
    return (host, requests, withdrawn)
  }

  /// A viewer the host doesn't know, asking for a code.
  func ask(_ host: RemoteHost, as fingerprint: String, name: String = "Fake", stream: UInt64 = 1) -> FakeViewer {
    let (hostSide, viewerSide) = LoopbackTransport.pair(viewerFingerprint: fingerprint)
    let viewer = FakeViewer(viewerSide)
    host.accept(hostSide)
    let nonce = PairingCode.nonce()
    let commitment = PairingCode.commitment(side: .viewer, fingerprint: fingerprint, nonce: nonce)
    viewer.say(.hello(Hello(role: .viewer, deviceName: name, codecs: [.h264], streamID: stream, commitment: commitment)))
    Task {
      while !viewer.messages.contains(where: { if case .pairing(.commit) = $0 { true } else { false } }) {
        try? await Task.sleep(for: .milliseconds(5))
      }
      viewer.say(.pairing(.reveal(nonce)))
    }
    return viewer
  }

  func bye(_ viewer: FakeViewer) -> String? {
    viewer.messages.lazy.compactMap { if case .bye(let reason) = $0 { reason } else { nil } }.first
  }

  func approved(_ viewer: FakeViewer) -> Bool {
    viewer.messages.contains { if case .pairing(.approved) = $0 { true } else { false } }
  }

  @Test func devicesWaitingTakeNoPlaceFromApprovedOnes() async throws {
    let (host, requests, _) = makeHost(maxViewers: 1)
    defer { host.disconnect() }
    // More than maxViewers ask at once: all of them reach the user.
    let first = ask(host, as: "viewer-a")
    let second = ask(host, as: "viewer-b")
    #expect(await waitUntil { requests.all.count == 2 })
    #expect(bye(first) == nil)
    #expect(bye(second) == nil)

    let a = try #require(requests.all.first { $0.fingerprint == "viewer-a" })
    let b = try #require(requests.all.first { $0.fingerprint == "viewer-b" })
    a.approve()
    #expect(await waitUntil { approved(first) })
    // The limit counts when someone is let in.
    b.approve()
    #expect(await waitUntil { bye(second) != nil })
    #expect(!approved(second))
  }

  @Test func theQueueOfThoseWaitingIsBounded() async throws {
    let (host, requests, _) = makeHost(maxPending: 2)
    defer { host.disconnect() }
    _ = ask(host, as: "viewer-a")
    _ = ask(host, as: "viewer-b")
    #expect(await waitUntil { requests.all.count == 2 })
    let third = ask(host, as: "viewer-c")
    #expect(await waitUntil { bye(third) != nil })
    #expect(requests.all.count == 2)
  }

  @Test func aRequestNobodyAnswersGivesUpAndLeavesRoom() async throws {
    let (host, requests, withdrawn) = makeHost(maxPending: 1, timeout: 0.5)
    defer { host.disconnect() }
    let first = ask(host, as: "viewer-a")
    #expect(await waitUntil { requests.first != nil })
    #expect(await waitUntil { bye(first) != nil })
    #expect(await waitUntil { withdrawn.ids.contains(requests.first!.id) })
    #expect(await waitUntil { host.streamCount == 0 })
    _ = ask(host, as: "viewer-b")
    #expect(await waitUntil { requests.all.count == 2 })
  }

  @Test func aDeviceThatLeavesWithdrawsItsRequest() async throws {
    let (host, requests, withdrawn) = makeHost()
    defer { host.disconnect() }
    let viewer = ask(host, as: "viewer-a")
    #expect(await waitUntil { requests.first != nil })
    viewer.connection.close()
    #expect(await waitUntil { withdrawn.ids == [requests.first!.id] })
  }

  @Test func anAnswerAppliesToTheRequestOnScreen() async throws {
    let (host, requests, _) = makeHost()
    defer { host.disconnect() }
    let victim = ask(host, as: "viewer-a", name: "My iPad")
    #expect(await waitUntil { requests.all.count == 1 })
    var queue = PairingQueue()
    queue.add(requests.all[0])
    queue.showNext()
    let onScreen = try #require(queue.shown)
    // The attacker asks while the user is about to click Allow: what's on screen doesn't change.
    let attacker = ask(host, as: "viewer-b", name: "My iPad")
    #expect(await waitUntil { requests.all.count == 2 })
    queue.add(requests.all[1])
    queue.showNext()
    #expect(queue.shown?.id == onScreen.id)

    let answered = queue.take(onScreen.id)
    try #require(answered).approve()
    #expect(await waitUntil { approved(victim) })
    #expect(!approved(attacker))
    // The dialog answered once: a second click, meant for what was there, finds nothing to answer.
    let again = queue.take(onScreen.id)
    #expect(again == nil)
    #expect(queue.shown == nil)
    queue.showNext()
    #expect(queue.shown?.fingerprint == "viewer-b")
    let late = queue.take(onScreen.id)
    #expect(late == nil)
    #expect(queue.shown?.fingerprint == "viewer-b")
  }

  @Test func aRequestThatLeavesTheScreenDoesntMoveTheNextUnderTheClick() throws {
    var queue = PairingQueue()
    let request = { (id: UUID) in
      RemoteHost.PairingRequest(id: id, deviceName: "x", fingerprint: "y", code: "000000") { _, _ in }
    }
    let (a, b) = (UUID(), UUID())
    queue.add(request(a))
    queue.add(request(b))
    queue.showNext()
    let wasShown = queue.withdraw(a)
    #expect(wasShown)
    #expect(queue.shown == nil)  // the caller waits a moment before the next
    queue.showNext()
    #expect(queue.shown?.id == b)
    let wasShownAgain = queue.withdraw(a)
    #expect(!wasShownAgain)
  }

  @Test func approvingADeviceApprovesItsOtherStreams() async throws {
    let (host, requests, withdrawn) = makeHost()
    defer { host.disconnect() }
    let first = ask(host, as: "viewer-a", stream: 1)
    let second = ask(host, as: "viewer-a", stream: 2)
    #expect(await waitUntil { requests.all.count == 2 })
    requests.all[0].approve(.viewOnly)
    #expect(await waitUntil { approved(first) && approved(second) })
    #expect(await waitUntil { withdrawn.ids.contains(requests.all[1].id) })
  }

  @Test func aDeviceNameCantRearrangeTheDialog() {
    #expect(RemoteHost.PairingRequest.displayName("iPad\u{202E}daPi\nline two\u{0007}") == "iPaddaPiline two")
    #expect(RemoteHost.PairingRequest.displayName("  \n ") == "Unnamed device")
    #expect(RemoteHost.PairingRequest.displayName(String(repeating: "a", count: 500)).count == 64)
    #expect(RemoteHost.PairingRequest.displayName("Анна’s iPad") == "Анна’s iPad")
  }
}

final class Withdrawn: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: [UUID] = []
  var ids: [UUID] { lock.withLock { stored } }
  func add(_ id: UUID) { lock.withLock { stored.append(id) } }
}
