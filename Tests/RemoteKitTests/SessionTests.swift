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

  func attach(_ viewer: RemoteViewer) {
    viewer.onStateChange = { [self] state in
      lock.withLock {
        states.append(state)
        if case .pairing(let code) = state { pairingCodes.append(code) }
      }
    }
    viewer.onFrame = { [self] frame in
      let n = SyntheticSource.readFrameNumber(from: frame.image as! CVPixelBuffer)
      lock.withLock { if let n { frameNumbers.append(n) } }
    }
  }

  var frames: [UInt32] { lock.withLock { frameNumbers } }
  var streaming: Bool { lock.withLock { states.contains { if case .streaming = $0 { true } else { false } } } }
}

func waitUntil(_ timeout: Double = 10, _ condition: () -> Bool) async -> Bool {
  let deadline = Date().addingTimeInterval(timeout)
  while Date() < deadline {
    if condition() { return true }
    try? await Task.sleep(for: .milliseconds(20))
  }
  return condition()
}

@Suite(.serialized) struct SessionTests {
  func makeHost(trust: TrustStore, injector: RecordingInjector, fingerprint: String = "loopback-host") -> RemoteHost {
    RemoteHost(
      configuration: .init(deviceName: "Test Mac", fingerprint: fingerprint, fps: 60),
      trust: trust, injector: injector, makeSource: { SyntheticSource(width: 640, height: 360) })
  }

  @Test func pairsStreamsAndInjectsOverLoopback() async throws {
    let injector = RecordingInjector()
    let host = makeHost(trust: MemoryTrustStore(), injector: injector)
    let requests = PairingRequests()
    host.onPairingRequest = { requests.add($0) }
    let (hostSide, viewerSide) = LoopbackTransport.pair()
    let viewer = RemoteViewer(deviceName: "Test iPad", connection: viewerSide, trust: MemoryTrustStore())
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
    let viewer = RemoteViewer(deviceName: "Test iPad", connection: viewerSide, trust: MemoryTrustStore())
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
    let viewer = RemoteViewer(deviceName: "Test iPad", connection: viewerSide, trust: MemoryTrustStore())
    let probe = ViewerProbe()
    probe.attach(viewer)
    host.accept(hostSide)
    viewer.start()
    // Losses cost frames until the next keyframe, but the stream keeps going.
    #expect(await waitUntil(15) { probe.frames.count >= 40 })
    viewer.close()
  }

  @Test func deniedViewerIsClosed() async {
    let host = makeHost(trust: MemoryTrustStore(), injector: RecordingInjector())
    host.onPairingRequest = { $0.deny() }
    let (hostSide, viewerSide) = LoopbackTransport.pair()
    let viewer = RemoteViewer(deviceName: "Stranger", connection: viewerSide, trust: MemoryTrustStore())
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
      trust: MemoryTrustStore([viewerIdentity.fingerprint: "Test iPad"]), injector: RecordingInjector(),
      fingerprint: hostIdentity.fingerprint)
    let listener = QUICListener(identity: hostIdentity, serviceName: nil)
    try listener.start { host.accept($0) }
    #expect(await waitUntil { listener.port != nil })
    let port = try #require(listener.port)

    let connection = QUICTransport.connect(
      to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!), identity: viewerIdentity)
    let viewer = RemoteViewer(deviceName: "Test iPad", connection: connection, trust: MemoryTrustStore())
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
  private var all: [RemoteHost.PairingRequest] = []
  func add(_ r: RemoteHost.PairingRequest) { lock.withLock { all.append(r) } }
  var first: RemoteHost.PairingRequest? { lock.withLock { all.first } }
}
