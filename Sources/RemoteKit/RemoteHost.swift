import Foundation
import RemoteCodec
import RemoteCore
import RemoteInput

/// Serves up to `maxViewers` viewers at once (an agent driving while someone watches), each in as many streams as it
/// opens (one per window): approves them (or asks the user), then streams each stream's capture source, injects its
/// input and runs its jobs (the agent tools, `JobRunner`). Every layer comes in from outside, so tests and
/// experiments can swap any of them.
public final class RemoteHost: @unchecked Sendable {
  public struct Configuration: Sendable {
    public var deviceName: String
    public var codecs: [VideoCodec]
    public var bitrate: Int
    public var fps: Int
    public var maxDimension: Int
    /// Send a smaller picture when the link's bitrate can't carry a sharp full-size one, for the viewer to upscale.
    public var scalesResolution: Bool
    /// A secret that approves a viewer without asking (`Hello.tokenProof`): agents whose identity changes with every
    /// build. Nil: every new viewer is asked about.
    public var agentToken: String?
    /// Let viewers' jobs launch and quit apps, read their output and the clipboard (Ideas/Remote Agents.md).
    public var hostTools = false
    /// How many different approved viewers may watch at once.
    public var maxViewers = 4
    /// How many connections may wait for the user's answer at once, and for how long (seconds).
    public var maxPending = 8
    public var pairingTimeout: Double = 120

    public init(
      deviceName: String, codecs: [VideoCodec] = [.hevc, .h264], bitrate: Int = 20_000_000,
      fps: Int = 60, maxDimension: Int = 2560, scalesResolution: Bool = true
    ) {
      self.deviceName = deviceName
      self.codecs = codecs
      self.bitrate = bitrate
      self.fps = fps
      self.maxDimension = maxDimension
      self.scalesResolution = scalesResolution
    }
  }

  public struct PairingRequest: Sendable, Identifiable {
    /// This connection's request: a device can't take over the answer to an earlier one.
    public let id: UUID
    /// As the device calls itself, cleaned (`PairingRequest.displayName`), which proves nothing: the code does.
    public let deviceName: String
    public let fingerprint: String
    public let code: String
    let decide: @Sendable (Grant?, Bool) -> Void
    public func approve(_ grant: Grant = .fullControl) { decide(grant, true) }
    /// For this connection only: it asks again next time (a Debug run's auto-approval, which keeps no record).
    public func approveOnce(_ grant: Grant = .fullControl) { decide(grant, false) }
    public func deny() { decide(nil, false) }

    /// A device's name fit for a dialog: it chose it, so no control or direction characters to rearrange the text, and
    /// a short line.
    public static func displayName(_ name: String) -> String {
      let kept = name.unicodeScalars.filter { scalar in
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .surrogate, .unassigned: false
        default: true
        }
      }
      let clean = String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespacesAndNewlines)
      return clean.isEmpty ? "Unnamed device" : String(clean.prefix(64))
    }
  }

  public enum State: Sendable, Equatable {
    case idle
    case pairing(viewer: String, code: String)
    case streaming(viewer: String, StreamInfo)
  }

  public typealias EncoderFactory =
    @Sendable (EncoderSettings, @escaping @Sendable (EncodedFrame) -> Void) throws -> any VideoEncoder

  public let configuration: Configuration
  private let makeSource: @Sendable () -> any CaptureSource
  private let injector: any InputInjector
  private let trust: any TrustStore
  private let makeEncoder: EncoderFactory
  private let lock = NSLock()
  private var sessions: [Session] = []
  /// Connections whose viewer and stream aren't known yet.
  private var connecting: [Session] = []

  /// The windows a viewer may pick, and a capture source for one (set by the app when viewers choose what they see;
  /// nil when the host shares one thing).
  public struct WindowSources: Sendable {
    public var list: @Sendable () -> [WindowInfo]
    public var make: @Sendable (UInt32) -> (any CaptureSource)?
    public init(list: @escaping @Sendable () -> [WindowInfo], make: @escaping @Sendable (UInt32) -> (any CaptureSource)?) {
      self.list = list
      self.make = make
    }
  }
  public var windowSources: WindowSources?
  /// The user's other devices, when this host shares a vault with them: they come in without a code.
  public var deviceKeys: (any DeviceKeys)?
  /// Whether someone is at this device. Nil: nobody can tell, so grants that need someone there don't work.
  public var isAttended: (@Sendable () -> Bool)?
  /// The most streams one viewer may open.
  public var maxStreams = 8

  /// A device waits for the user's answer. Several can at once: keep them in a `PairingQueue`.
  public var onPairingRequest: (@Sendable (PairingRequest) -> Void)?
  /// A request that needs no answer any more: the device left, it timed out, or another stream of its was approved.
  public var onPairingWithdrawn: (@Sendable (UUID) -> Void)?
  public var onStateChange: (@Sendable (State) -> Void)?

  public init(
    configuration: Configuration, trust: any TrustStore, injector: any InputInjector,
    makeSource: @escaping @Sendable () -> any CaptureSource,
    makeEncoder: @escaping EncoderFactory = RemoteHost.platformEncoder
  ) {
    self.configuration = configuration
    self.trust = trust
    self.injector = injector
    self.makeSource = makeSource
    self.makeEncoder = makeEncoder
  }

  /// VideoToolbox on Apple platforms; elsewhere the app passes its own (Media Foundation on Windows).
  public static let platformEncoder: EncoderFactory = { settings, onEncoded in
    #if canImport(VideoToolbox)
    try VideoToolboxEncoder(settings: settings, onEncoded: onEncoded)
    #else
    throw RemoteHostError.noEncoder
    #endif
  }

  /// The host's wired link-local addresses and port, sent to the viewer so it can move to a cable (set by the app,
  /// which knows the network side).
  public var links: (@Sendable () -> HostLinks?)?

  /// Takes a new connection. Once its viewer and stream are known (its hello): another viewer is turned away while
  /// one is connected, the connected viewer's stream arriving again over another link (the USB cable) moves there,
  /// and a new stream of the connected viewer is one more stream.
  public func accept(_ connection: any Connection) {
    let session = Session(host: self, connection: connection)
    lock.withLock { connecting.append(session) }
    session.start()
  }

  public func disconnect() {
    for session in lock.withLock({ sessions + connecting }) { session.close() }
  }

  /// Ends every stream of one viewer, at once: revoking its trust alone would leave it watching and controlling until
  /// it leaves. Take it out of the trust store first, or it comes straight back.
  public func disconnect(viewer fingerprint: String) {
    for session in lock.withLock({ sessions.filter { $0.peerFingerprint == fingerprint } }) { session.remove() }
  }

  /// Changes what a viewer may do: for its next visit, and at once in every stream it has open.
  public func setGrant(_ grant: Grant, viewer fingerprint: String) {
    if var entry = trust.entry(fingerprint) {
      entry.grant = grant
      trust.save(entry)
    }
    for session in lock.withLock({ sessions.filter { $0.peerFingerprint == fingerprint } }) { session.change(grant) }
  }

  /// Streams open now.
  public var streamCount: Int { lock.withLock { sessions.count } }

  enum Placement {
    case primary
    case moved(into: Session)
    case busy
  }

  /// Decides what a new connection's session is, once its viewer and stream are known.
  func place(_ candidate: Session, peer: PeerIdentity, stream: UInt64) -> Placement {
    // A viewer may open several streams, and up to `maxViewers` approved viewers may watch at once: one nobody approved
    // takes no place from them, or anyone on the network could fill the host (`admit` checks again on approval). Those
    // waiting are bounded on their own.
    lock.withLock {
      connecting.removeAll { $0 === candidate }
      if let same = sessions.first(where: {
        $0 !== candidate && $0.peerFingerprint == peer.fingerprint && $0.streamID == stream && $0.isApproved
      }) {
        return .moved(into: same)
      }
      let mine = sessions.filter { $0.peerFingerprint == peer.fingerprint }
      let waiting = sessions.filter { !$0.isApproved }.count
      guard mine.count < maxStreams, waiting < configuration.maxPending else { return .busy }
      sessions.append(candidate)
      return .primary
    }
  }

  /// Lets a viewer in, if there's room for it among those approved.
  func admit(_ session: Session, fingerprint: String, grant: Grant) -> Bool {
    lock.withLock {
      let viewers = Set(sessions.filter { $0 !== session && $0.isApproved }.compactMap(\.peerFingerprint))
      guard viewers.contains(fingerprint) || viewers.count < configuration.maxViewers else { return false }
      session.markApproved(grant)
      return true
    }
  }

  /// The viewer's other streams waiting for an answer: the user has just answered for this device.
  func waitingStreams(of fingerprint: String, besides session: Session) -> [Session] {
    lock.withLock { sessions.filter { $0 !== session && !$0.isApproved && $0.peerFingerprint == fingerprint } }
  }

  func ended(_ session: Session) {
    let (wasOpen, nowIdle) = lock.withLock { () -> (Bool, Bool) in
      connecting.removeAll { $0 === session }
      guard sessions.contains(where: { $0 === session }) else { return (false, false) }
      sessions.removeAll { $0 === session }
      return (true, sessions.isEmpty)
    }
    if wasOpen, nowIdle { onStateChange?(.idle) }
  }

  // MARK: - One viewer

  final class Session: JobSession, @unchecked Sendable {
    // Strong on purpose: the host drops the session when it ends, which breaks the cycle.
    let host: RemoteHost
    /// The link in use; replaced when the viewer moves to another one.
    private(set) var connection: any Connection
    private var connectionID = 0
    let lock = NSLock()
    var peer: PeerIdentity?
    var hello: Hello?
    var approved = false
    /// What this viewer may do; nothing until it's approved. Every message goes through it (`handle`).
    var grant = Grant.nothing
    /// The check of a grant with limits is running.
    var watchesGrant = false
    /// The viewer doesn't know this host yet (`Hello.needsCode`) and hasn't said it believes it: no stream until then.
    var awaitingViewer = false
    var streamStarted = false
    /// The code exchange (`PairingState`): this side's nonce, once it committed to it; the code once both are out.
    var nonce: Data?
    var codeShown = false
    /// The request the user hasn't answered yet.
    var requestID: UUID?
    /// Which of the viewer's streams this is, and whether the host has placed it yet.
    var streamID: UInt64 = 0
    var placed = false
    /// What the viewer asked for: its settings, the part of the source it shows (empty: hidden, so paused), and the
    /// window (0: what the host shares).
    var viewerSettings = StreamSettings.automatic
    /// The viewer's screen when it changed after the hello (`ControlMessage.screen`): its longest side in pixels.
    var viewerScreen: Int?
    /// The input mode the viewer picked for this session (nil: the host's default).
    var inputMode: InputMode?
    var viewport = NormalizedRect.full
    var windowID: UInt32 = 0
    var title = ""
    var codec: VideoCodec = .hevc
    var capture = CaptureSettings()
    /// A codec or frame rate change takes a new encoder.
    var rebuildEncoder = false
    /// Frame numbers continue across encoders, so the viewer's reassembly doesn't see them start over.
    var frameCounter: UInt32 = 0
    var source: (any CaptureSource)?
    var encoder: (any VideoEncoder)?
    var request: EncodeRequest = .normal
    var lastRecovery: UInt64 = 0
    var streamInfo: StreamInfo?
    var closed = false
    /// The share of parity shards per block, and the encoder's bitrate, tuned from the viewer's loss reports.
    var parity = 0.15
    var bitrate = 0
    var calmSeconds = 0
    var queuedSeconds = 0
    /// Long-term reference tokens by frame index since the latest keyframe: a keyframe clears the decoder's
    /// references, so acknowledgements of earlier frames must not reach the encoder.
    var ltrTokens: [UInt32: UInt32] = [:]
    /// The last 90 frames' datagrams by block, for resends.
    var sent: [UInt32: [(dataCount: Int, packets: [Data])]] = [:]
    var sentOrder: [UInt32] = []
    var resentPackets = 0
    var lastDecrease: UInt64 = 0
    /// The resolution step, the captured size it applies to, and this second's frames given to the encoder and
    /// put out by it (rate control drops frames when the bitrate can't carry the picture).
    var ladder = ResolutionLadder()
    var captureSize: (width: Int, height: Int)?
    var submittedFrames = 0
    var encodedFrames = 0
    #if canImport(VideoToolbox)
    let scaler = FrameScaler()
    #endif
    lazy var pacer = DatagramPacer { [weak self] packet in self?.lock.withLock({ self?.connection })?.sendDatagram(packet) }
    /// Another session's link this one now only forwards from (the viewer moved there).
    weak var movedInto: Session?
    /// When the source last made a frame and the viewer's input last arrived, for jobs' waits and times.
    private(set) var lastFrameAt: UInt64 = 0
    private(set) var lastInputAt: UInt64 = 0
    lazy var jobs = JobRunner(session: self, host: host)

    var jobSource: (any CaptureSource)? { lock.withLock { source } }
    var jobGrant: Grant { lock.withLock { grant } }
    func jobSend(_ message: ControlMessage) { send(message) }
    func noteInput(at time: UInt64) { lock.withLock { lastInputAt = time } }

    /// Jobs waiting on frames while the video is paused.
    private var captureHolds = 0

    func holdCapture(_ held: Bool) {
      lock.withLock { captureHolds += held ? 1 : -1 }
      // Kept a moment after a wait: the next step of the same run (input, then another wait) finds it running.
      applyPause(after: held ? .zero : .seconds(2))
    }

    /// The source makes frames only while the viewer shows the video or a job waits on them (read when the task
    /// runs, so the last of several quick changes wins).
    private func applyPause(after delay: Duration = .zero) {
      guard let source = lock.withLock({ source }) else { return }
      Task { [self] in
        if delay > .zero { try? await Task.sleep(for: delay) }
        let paused = lock.withLock { viewport.isEmpty && captureHolds == 0 }
        await source.setPaused(paused)
      }
    }

    /// Input for the shared content: the demo pattern takes it itself, everything else goes through the injector.
    func jobInject(_ event: InputEvent) {
      // The one way to the injector, for the viewer's input and for jobs': what the viewer may do is checked here too.
      guard let source = lock.withLock({ grant.input ? source : nil }) else { return }
      if let interactive = source as? any InteractiveSource {
        interactive.receive(event)
      } else if let geometry = source.geometry {
        #if os(macOS)
        if let mac = host.injector as? MacInputInjector, let mode = lock.withLock({ inputMode }) {
          return mac.inject(event, into: geometry, likeLocalMouse: mode == .localMouse)
        }
        #endif
        host.injector.inject(event, into: geometry)
      }
    }

    /// This session's input mode where the host lets viewers choose (a Mac's shared windows): the viewer's pick, else
    /// the host's default. Nil elsewhere: Linux and Windows hosts drive the real pointer, and a whole display or the
    /// test pattern has one way in.
    var currentInputMode: InputMode? {
      #if os(macOS)
      if let mac = host.injector as? MacInputInjector {
        return lock.withLock { inputMode } ?? (mac.controlsLikeLocalMouse ? .localMouse : .background)
      }
      #endif
      return nil
    }

    /// The viewer's pick: the local mouse only while the Mac lets Remote drive it (Accessibility, which the Mac is
    /// asked for when it isn't granted). The answer is the mode used.
    private func chooseInputMode(_ wanted: InputMode) {
      #if os(macOS)
      guard let mac = host.injector as? MacInputInjector, let was = currentInputMode else { return }
      let mode: InputMode =
        wanted == .localMouse && MacInputInjector.canControlLocalMouse(prompt: true) ? .localMouse : .background
      lock.withLock { inputMode = mode }
      // What the session held on the Mac's own pointer and keyboard comes up as it goes back to the background.
      if was == .localMouse, mode == .background, let geometry = jobSource?.geometry {
        mac.display.releaseAll(into: geometry)
      }
      remoteLog("host", "input mode \(mode) (asked for \(wanted))")
      send(.inputMode(mode))
      #endif
    }

    private static let linkIDs = NSLock()
    nonisolated(unsafe) private static var lastLinkID = 0
    static func nextLinkID() -> Int { linkIDs.withLock { lastLinkID += 1; return lastLinkID } }

    var peerFingerprint: String? { lock.withLock { peer?.fingerprint } }
    var isApproved: Bool { lock.withLock { approved } }

    func markApproved(_ new: Grant) {
      lock.withLock {
        approved = true
        grant = new
      }
    }

    init(host: RemoteHost, connection: any Connection) {
      self.host = host
      self.connection = connection
    }

    func start() {
      let id = lock.withLock { () -> Int in
        connectionID = Session.nextLinkID()
        return connectionID
      }
      connection.start { [weak self] event in self?.handle(event, link: id) }
    }

    func handle(_ event: ConnectionEvent, link: Int) {
      if let target = movedInto { return target.handle(event, link: link) }
      guard link == lock.withLock({ connectionID }) else { return }  // the link the viewer left
      switch event {
      case .ready(let identity):
        lock.withLock { peer = identity }
      case .message(let data):
        guard let message = try? ControlMessage(decoding: data) else { return }
        handle(message)
      case .datagram:
        break
      case .closed(let reason):
        // A link that failed (the cable unplugged, Wi-Fi gone) isn't the viewer leaving: keep capturing for a while
        // in case it comes back over another link.
        guard reason != nil, isApproved else { return teardown() }
        let orphan = lock.withLock { () -> Int in
          orphaned += 1
          return orphaned
        }
        remoteLog("host", "the viewer's link failed (\(reason!)); waiting for it to come back")
        DispatchQueue.global().asyncAfter(deadline: .now() + 6) { [weak self] in
          guard let self, self.lock.withLock({ self.orphaned == orphan && !self.resumed(since: orphan) }) else { return }
          remoteLog("host", "the viewer didn't come back")
          self.teardown()
        }
      }
    }

    /// Bumped when a link fails and when the viewer comes back, so a pending give-up knows it's stale.
    var orphaned = 0
    var resumedAt = 0
    func resumed(since orphan: Int) -> Bool { resumedAt >= orphan }

    /// The viewer reached this host again over `newConnection` (a better link): stream there from now on.
    /// The session the new link's events arrive at, kept alive here: the connection holds it weakly.
    var forwarder: Session?

    func move(to newConnection: any Connection, link: Int, forwarder: Session) {
      let old = lock.withLock { () -> any Connection in
        let old = connection
        connection = newConnection
        connectionID = link
        self.forwarder = forwarder
        resumedAt = orphaned
        // Announce the stream again on the new link: an announcement sent on the old one as the viewer left is lost.
        streamInfo = nil
        return old
      }
      remoteLog("host", "the viewer moved to another link")
      // The viewer closes the old link once it has switched; the host's side may be ready first, so it only
      // closes it later, in case the viewer never does.
      DispatchQueue.global().asyncAfter(deadline: .now() + 2) { old.close() }
      requestRecovery(.keyframe)
    }

    func handle(_ message: ControlMessage) {
      // Until the viewer is approved it hears only the pairing answer and has no say over the stream: anyone on the
      // network can open a connection, and the window list names what's open here. It repeats its wishes on approval.
      switch message {
      case .hello, .ping, .bye, .pairing: break
      default: guard isApproved else { return }
      }
      guard grantHolds() else { return }
      guard lock.withLock({ grant }).allows(message) else {
        remoteLog("host", "this viewer's grant doesn't allow \(message)")
        if case .job(let request) = message {
          send(.jobResult(JobResult(id: request.id, ok: false, text: "failed: this device isn't allowed to run jobs here")))
        }
        return
      }
      switch message {
      case .pairing(.viewerConfirmed):
        lock.withLock { awaitingViewer = false }
        beginIfReady()
      case .pairing(.codeNeeded):
        askForCode()
      case .pairing(.reveal(let viewerNonce)):
        showCode(viewerNonce: viewerNonce)
      case .hello(let viewerHello):
        // A viewer that moved links says hello again in case this host had given up on it; this session hadn't.
        if isApproved { return }
        guard viewerHello.role == .viewer, let peer = lock.withLock({ peer }) else { return close() }
        guard viewerHello.version == Hello.protocolVersion else {
          send(.bye(reason: "\(host.configuration.deviceName) runs another version of Remote. Update both devices."))
          return close()
        }
        if !lock.withLock({ placed }) {
          lock.withLock {
            placed = true
            streamID = viewerHello.streamID
          }
          switch host.place(self, peer: peer, stream: viewerHello.streamID) {
          case .primary:
            DispatchQueue.global().asyncAfter(deadline: .now() + host.configuration.pairingTimeout) { [weak self] in
              self?.giveUpWaiting()
            }
          case .moved(let current):
            movedInto = current
            current.move(to: connection, link: lock.withLock { connectionID }, forwarder: self)
            return
          case .busy:
            send(.bye(reason: "\(host.configuration.deviceName) is already shared with another device."))
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { [connection] in connection.close() }
            return
          }
        }
        lock.withLock {
          hello = viewerHello
          self.hello?.deviceName = PairingRequest.displayName(viewerHello.deviceName)
          awaitingViewer = viewerHello.needsCode
        }
        let own = connection.localFingerprint
        let token = host.configuration.agentToken.flatMap { $0.isEmpty ? nil : $0 }
        if let token,
          SHA256Digest.constantTimeEqual(
            viewerHello.tokenProof, AgentToken.viewerProof(token: token, viewer: peer.fingerprint, host: own))
        {
          remoteLog("host", "\(viewerHello.deviceName) knows the agent token: approved")
          approve(
            remember: false, grant: .fullControl, tokenProof: AgentToken.hostProof(token: token, viewer: peer.fingerprint, host: own))
        } else if let keys = host.deviceKeys, let proof = viewerHello.deviceProof,
          keys.verify(proof, of: DeviceProof.message(side: .viewer, signer: peer.fingerprint, peer: own))
        {
          remoteLog("host", "\(viewerHello.deviceName) is one of this user's devices: approved")
          if let mine = keys.sign(DeviceProof.message(side: .host, signer: own, peer: peer.fingerprint)) {
            send(.pairing(.hostProof(mine)))
          }
          approve(remember: false, grant: .fullControl)
        } else if let entry = host.trust.entry(peer.fingerprint), !entry.grant.isExpired, !viewerHello.needsCode {
          approve(remember: false, grant: entry.grant)
        } else {
          askForCode()
        }
      case .requestKeyframe:
        remoteLog("host", "the viewer asks for a recovery point")
        requestRecovery(.recovery)
      case .ackLTR(let index):
        let (encoder, token) = lock.withLock { (encoder, ltrTokens[index]) }
        if let token { encoder?.acknowledge(ltrToken: token) }
      case .lossReport(let report):
        adapt(to: report)
      case .nack(let entries):
        resend(entries)
      case .streamSettings(let settings):
        apply(settings)
      case .viewport(let rect):
        show(rect)
      case .screen(let maxDimension):
        guard maxDimension > 0 else { break }
        remoteLog("host", "viewer screen: \(maxDimension)")
        // The capture's size follows the same way a change of the viewer's settings does.
        apply(lock.withLock {
          viewerScreen = Int(maxDimension)
          return viewerSettings
        })
      case .listWindows:
        send(.windows(host.windowSources?.list() ?? []))
      case .selectWindow(let id):
        switchWindow(to: id)
      case .inputMode(let mode):
        chooseInputMode(mode)
      case .input(let event):
        remoteLog("input", "\(event)")
        noteInput(at: Clock.now())
        jobInject(event)
      case .job(let request):
        jobs.run(request)
      case .ping(let t):
        send(.pong(t))
      case .bye:
        close()
      case .pairing, .streamStarted, .pong, .links, .windows, .jobData, .jobResult:
        break
      }
    }

    /// Commits to a nonce: the viewer already did in its hello, and reveals first.
    private func askForCode() {
      let nonce = lock.withLock { () -> Data? in
        guard self.nonce == nil else { return nil }
        self.nonce = PairingCode.nonce()
        return self.nonce
      }
      guard let nonce else { return }
      let commitment = PairingCode.commitment(side: .host, fingerprint: connection.localFingerprint, nonce: nonce)
      send(.pairing(.commit(commitment)))
    }

    /// The viewer's nonce: it has to match the commitment in its hello. Only then does this side's go out, and the
    /// user sees the code.
    private func showCode(viewerNonce: Data) {
      let state = lock.withLock { () -> (peer: PeerIdentity, hello: Hello, nonce: Data)? in
        guard let peer, let hello, let nonce, !codeShown else { return nil }
        codeShown = true
        return (peer, hello, nonce)
      }
      guard let state else { return }
      let (peer, hello, nonce) = state
      guard PairingCode.commitment(side: .viewer, fingerprint: peer.fingerprint, nonce: viewerNonce) == hello.commitment
      else {
        remoteLog("host", "\(hello.deviceName)'s nonce doesn't match its commitment")
        return close()
      }
      send(.pairing(.reveal(nonce)))
      let code = PairingCode.make(
        viewerNonce: viewerNonce, hostNonce: nonce, viewer: peer.fingerprint, host: connection.localFingerprint)
      host.onStateChange?(.pairing(viewer: hello.deviceName, code: code))
      let id = UUID()
      lock.withLock { requestID = id }
      let request = PairingRequest(id: id, deviceName: hello.deviceName, fingerprint: peer.fingerprint, code: code) {
        [weak self] grant, remember in
        guard let self else { return }
        self.lock.withLock { self.requestID = nil }
        if let grant {
          self.approve(remember: remember, grant: grant)
        } else {
          self.send(.pairing(.denied))
          self.close()
        }
      }
      host.onPairingRequest?(request)
    }

    func approve(remember: Bool, grant: Grant, tokenProof: Data = Data()) {
      guard let peer = lock.withLock({ peer }), let hello = lock.withLock({ hello }) else { return }
      guard host.admit(self, fingerprint: peer.fingerprint, grant: grant) else {
        send(.bye(reason: "\(host.configuration.deviceName) is already shared with as many devices as it can."))
        return DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { [connection] in connection.close() }
      }
      if remember { host.trust.trust(peer.fingerprint, name: hello.deviceName, grant: grant) }
      guard grantHolds() else { return }
      withdrawRequest()
      send(.pairing(.approved(grant: grant, tokenProof: tokenProof)))
      watchGrant()
      beginIfReady()
      guard remember else { return }
      // The user answered for this device: its other streams don't ask again.
      for stream in host.waitingStreams(of: peer.fingerprint, besides: self) {
        stream.approve(remember: false, grant: grant)
      }
    }

    private func withdrawRequest() {
      let id = lock.withLock { () -> UUID? in
        defer { requestID = nil }
        return requestID
      }
      if let id { host.onPairingWithdrawn?(id) }
    }

    /// Nobody answered: a request doesn't hold its place forever, or waiting ones could keep others out.
    private func giveUpWaiting() {
      guard !isApproved, !lock.withLock({ closed }) else { return }
      remoteLog("host", "nobody answered this viewer")
      send(.bye(reason: "Nobody answered on \(host.configuration.deviceName)."))
      close()
      teardown()
    }

    /// Whether an approved viewer's grant still holds; one that ran out or needs someone here ends the session. Off the
    /// wire there's nothing to trust, so it's checked on this device's clock on every message and on a timer.
    private func grantHolds() -> Bool {
      let (isApproved, grant) = lock.withLock { (approved, grant) }
      guard isApproved else { return true }
      let name = host.configuration.deviceName
      if grant.isExpired {
        remove(reason: "This device's access to \(name) has ended.")
        return false
      }
      if !grant.unattended, host.isAttended?() != true {
        remove(reason: "This device can use \(name) only while someone is there.")
        return false
      }
      return true
    }

    /// A grant with limits is checked each second as well, for a viewer that only watches and sends nothing.
    private func watchGrant() {
      let starts = lock.withLock { () -> Bool in
        guard !watchesGrant, grant.expires != 0 || !grant.unattended else { return false }
        watchesGrant = true
        return true
      }
      guard starts else { return }
      Task { [weak self] in
        while let self, !self.lock.withLock({ self.closed }), self.grantHolds() {
          try? await Task.sleep(for: .seconds(1))
        }
      }
    }

    /// The user changed what this viewer may do, during its session.
    func change(_ new: Grant) {
      let (isApproved, had) = lock.withLock { () -> (Bool, Grant) in
        let had = grant
        if approved { grant = new }
        return (approved, had)
      }
      guard isApproved else { return }
      if had.input, !new.input { releaseHeldInput() }
      guard new.view else {
        return remove(reason: "\(host.configuration.deviceName) no longer lets this device watch.")
      }
      guard grantHolds() else { return }
      send(.pairing(.grantChanged(new)))
      watchGrant()
    }

    /// The stream starts once the host approved and the viewer believes the host.
    private func beginIfReady() {
      let hello = lock.withLock { () -> Hello? in
        guard approved, !awaitingViewer, !streamStarted else { return nil }
        streamStarted = true
        return self.hello
      }
      guard let hello else { return }
      if let links = host.links?(), !links.addresses.isEmpty { send(.links(links)) }
      // Where the viewer may switch it: the mode its input goes in until it does.
      if lock.withLock({ grant.input }), let mode = currentInputMode { send(.inputMode(mode)) }
      // Allowed in but not to watch: nothing to send.
      if lock.withLock({ grant.view }) { startStreaming(hello) }
    }

    func startStreaming(_ hello: Hello) {
      guard let codec = lock.withLock({ chosenCodec(hello) }) else {
        send(.bye(reason: "No video format both devices support."))
        return close()
      }
      // The window the viewer asked for when the host lets viewers choose, otherwise what the host shares.
      var source = host.makeSource()
      var window: UInt32 = 0
      if hello.window != 0, let picked = host.windowSources?.make(hello.window) {
        source = picked
        window = hello.window
      }
      let settings = lock.withLock { () -> CaptureSettings in
        self.codec = codec
        self.source = source
        windowID = window
        title = source.name
        if hello.paused { viewport = .none }
        capture = captureSettings()
        return capture
      }
      start(source, settings, paused: hello.paused)
    }

    private func start(_ source: any CaptureSource, _ settings: CaptureSettings, paused: Bool = false) {
      Task { [self] in
        do {
          if paused { await source.setPaused(true) }
          try await source.start(settings) { [weak self] frame in self?.encode(frame) }
          if paused { announceWithoutFrames() }
        } catch {
          remoteLog("host", "capture failed: \(error)")
          self.send(.bye(reason: "The host couldn't capture its screen: \(error.localizedDescription)"))
          self.close()
        }
      }
    }

    /// For a viewer that starts paused: the stream's codec, source size, window and title without a frame (its size
    /// 0x0, no video yet); the first frame announces the real one.
    private func announceWithoutFrames() {
      let geometry = lock.withLock { source }?.geometry
      let (info, viewer) = lock.withLock { () -> (StreamInfo, String) in
        let info = StreamInfo(
          codec: codec, width: 0, height: 0, fps: UInt8(clamping: capture.fps), bitrate: 0,
          sourceWidth: UInt16(clamping: Int(geometry?.width ?? 0)),
          sourceHeight: UInt16(clamping: Int(geometry?.height ?? 0)), window: windowID, title: title)
        streamInfo = info
        return (info, hello?.deviceName ?? "")
      }
      remoteLog("host", "streaming to \(viewer), paused until it shows the video")
      send(.streamStarted(info))
      host.onStateChange?(.streaming(viewer: viewer, info))
    }

    /// The codec (under `lock`): the viewer's choice when both sides have it, otherwise the first both have.
    private func chosenCodec(_ hello: Hello) -> VideoCodec? {
      let common = host.configuration.codecs.filter { hello.codecs.contains($0) }
      if let wanted = viewerSettings.codec, common.contains(wanted) { return wanted }
      return common.first
    }

    /// Capture settings from the viewer's (under `lock`): its frame rate and size when it set them, otherwise the
    /// host's defaults within the viewer's screen; the region it shows.
    private func captureSettings() -> CaptureSettings {
      let config = host.configuration
      let screen = viewerScreen ?? Int(hello?.maxDimension ?? 2560)
      let fps = viewerSettings.fps > 0 ? Int(viewerSettings.fps) : min(config.fps, Int(hello?.maxFPS ?? 60))
      let dimension =
        viewerSettings.maxDimension > 0 ? min(Int(viewerSettings.maxDimension), 3840) : min(config.maxDimension, screen)
      return CaptureSettings(fps: fps, maxDimension: dimension, region: viewport.isEmpty ? capture.region : viewport.clamped())
    }

    /// The highest bitrate: the viewer's cap when it set one, otherwise the host's.
    private var ceiling: Int {
      viewerSettings.maxBitrate > 0 ? min(Int(viewerSettings.maxBitrate), 200_000_000) : host.configuration.bitrate
    }

    /// The viewer changed its settings: a new codec or frame rate takes a new encoder, a lower bitrate cap applies
    /// at once (a higher one is climbed to), and size and frame rate go to the capture.
    func apply(_ settings: StreamSettings) {
      let (source, capture, encoder, bitrate) = lock.withLock {
        () -> ((any CaptureSource)?, CaptureSettings, (any VideoEncoder)?, Int?) in
        viewerSettings = settings
        let codec = hello.flatMap { chosenCodec($0) } ?? self.codec
        let newCapture = captureSettings()
        if codec != self.codec || newCapture.fps != self.capture.fps { rebuildEncoder = true }
        self.codec = codec
        self.capture = newCapture
        var lowered: Int?
        if self.bitrate > ceiling {
          self.bitrate = ceiling
          lowered = ceiling
        }
        return (self.source, newCapture, self.encoder, lowered)
      }
      remoteLog("host", "viewer settings: \(settings)")
      if let bitrate { encoder?.setBitrate(bitrate) }
      if let source { Task { await source.update(capture) } }
    }

    /// The viewer shows `rect` of the source: capture just that, at full detail; nothing pauses the stream.
    func show(_ rect: NormalizedRect) {
      let (source, capture, resumed) = lock.withLock { () -> ((any CaptureSource)?, CaptureSettings, Bool) in
        let wasPaused = viewport.isEmpty
        viewport = rect
        if !rect.isEmpty { self.capture = captureSettings() }
        return (self.source, self.capture, wasPaused && !rect.isEmpty)
      }
      remoteLog("host", rect.isEmpty ? "the viewer hid the stream: paused" : "viewport \(rect)")
      applyPause()
      guard !rect.isEmpty, let source else { return }
      Task { await source.update(capture) }
      if resumed { requestRecovery(.keyframe) }
    }

    /// Shows another window in this stream, when the host lets viewers choose.
    func switchWindow(to id: UInt32) {
      guard let replacement = host.windowSources?.make(id) else { return }
      let (old, settings) = lock.withLock { () -> ((any CaptureSource)?, CaptureSettings) in
        let old = source
        source = replacement
        windowID = id
        title = replacement.name
        viewport = .full
        capture = captureSettings()
        capture.region = .full
        return (old, capture)
      }
      remoteLog("host", "switching to window \(id)")
      Task {
        await old?.stop()
        self.start(replacement, settings)
      }
    }

    func encode(_ captured: VideoFrame) {
      lock.withLock { lastFrameAt = captured.time }
      // A hidden stream sends nothing (its frames still update `lastFrame` for when it comes back).
      guard lock.withLock({ !viewport.isEmpty }) else { return }
      lock.withLock { submittedFrames += 1 }
      let frame = scaled(captured)
      lock.lock()
      if closed { lock.unlock(); return }
      let codec = self.codec
      let fps = capture.fps
      if rebuildEncoder {
        rebuildEncoder = false
        encoder?.invalidate()
        encoder = nil
      }
      if encoder == nil {
        // Start below the ceiling and climb: a first burst at full rate was lost on Wi-Fi.
        if bitrate == 0 { bitrate = min(ceiling, 8_000_000) }
        let settings = EncoderSettings(
          codec: codec, width: frame.width, height: frame.height, fps: fps, bitrate: bitrate)
        encoder = try? host.makeEncoder(settings) { [weak self] encoded in self?.sendFrame(encoded) }
      }
      let request = self.request
      self.request = .normal
      let encoder = encoder
      let geometry = source?.geometry
      let info = StreamInfo(
        codec: codec, width: UInt16(frame.width), height: UInt16(frame.height), fps: UInt8(clamping: fps),
        bitrate: UInt32(clamping: ceiling), sourceWidth: UInt16(clamping: Int(geometry?.width ?? 0)),
        sourceHeight: UInt16(clamping: Int(geometry?.height ?? 0)), window: windowID, title: title)
      let announce = streamInfo != info
      streamInfo = info
      lock.unlock()
      if announce {
        send(.streamStarted(info))
        host.onStateChange?(.streaming(viewer: lock.withLock { hello?.deviceName } ?? "", info))
      }
      encoder?.encode(frame, request: request)
    }

    func sendFrame(_ encoded: EncodedFrame) {
      var frame = encoded
      lock.withLock {
        frameCounter &+= 1
        frame.index = frameCounter
        encodedFrames += 1
        if frame.isKeyframe { ltrTokens = [:] }
        if let token = frame.ltrToken {
          ltrTokens[frame.index] = token
          if ltrTokens.count > 64, let oldest = ltrTokens.keys.min() { ltrTokens[oldest] = nil }
        }
      }
      if frame.isRecoveryPoint {
        remoteLog("host", "frame \(frame.index) \(frame.isKeyframe ? "keyframe" : "refresh") \(frame.data.count) bytes")
      }
      let (parity, fps, bitrate) = lock.withLock {
        (parity, Int(streamInfo?.fps ?? 60), encoder?.settings.bitrate ?? host.configuration.bitrate)
      }
      let blocks = MediaPacket.packetizeBlocks(
        frame, maxDatagramSize: lock.withLock { connection }.maxDatagramSize, parity: parity)
      lock.withLock {
        sent[frame.index] = blocks
        sentOrder.append(frame.index)
        if sentOrder.count > 90 { sent[sentOrder.removeFirst()] = nil }
      }
      pacer.enqueue(blocks.flatMap(\.packets), interval: 1 / Double(max(fps, 1)), bitrate: bitrate)
    }

    /// A captured frame at the current resolution step.
    func scaled(_ frame: VideoFrame) -> VideoFrame {
      let scale = lock.withLock { () -> Double in
        captureSize = (frame.width, frame.height)
        return ladder.scale
      }
      let (width, height) = ResolutionLadder.size(width: frame.width, height: frame.height, scale: scale)
      #if canImport(VideoToolbox)
      return scaler.scale(frame, width: width, height: height)
      #else
      return frame  // no scaler here yet: the ladder's steps don't apply
      #endif
    }

    /// Resends what the viewer asks for, ahead of the queue.
    func resend(_ entries: [NackEntry]) {
      let packets = lock.withLock { () -> [Data] in
        var out: [Data] = []
        for entry in entries {
          guard let blocks = sent[entry.frame] else { continue }
          let chosen = entry.block == NackEntry.wholeFrame ? Array(blocks.indices) : [Int(entry.block)]
          for b in chosen where b < blocks.count {
            let block = blocks[b]
            if entry.shards.isEmpty || entry.block == NackEntry.wholeFrame {
              out += block.packets.prefix(block.dataCount)
            } else {
              out += entry.shards.compactMap { Int($0) < block.packets.count ? block.packets[Int($0)] : nil }
            }
          }
        }
        resentPackets += out.count
        return out
      }
      if !packets.isEmpty { pacer.enqueueFirst(packets) }
    }

    /// A recovery point (`.recovery`: from an acknowledged long-term reference when the encoder has one) or a
    /// keyframe, at most every 200 ms.
    func requestRecovery(_ kind: EncodeRequest) {
      let now = Clock.now()
      let (encoder, frame): ((any VideoEncoder)?, VideoFrame?) = lock.withLock {
        guard kind == .keyframe || now - lastRecovery > 200_000 else { return (nil, nil) }
        lastRecovery = now
        request = kind
        return (encoder, source?.lastFrame)
      }
      // When the screen is still nothing new arrives, so encode the last frame again.
      if let encoder, let frame {
        lock.withLock { request = .normal }
        encoder.encode(scaled(frame), request: kind)
      }
    }

    /// Adapts to the link from the viewer's report each second.
    ///
    /// Sending more than the link carries doesn't lose datagrams at first: they queue (in QUIC and the access point),
    /// frames arrive later and later, and acknowledgements and recovery requests wait behind the video. Wi-Fi adds
    /// its own 25–35 ms of jitter even when nearly idle (an iPad, 2026-10-24), so only loss parity can't cover (over
    /// 8%) or frames queuing 60 ms or more for two seconds in a row cut the bitrate by a fifth; two calm seconds (under
    /// 3% loss and 40 ms) raise it by 15%, up to the configured bitrate. Parity covers the loss that remains: 10% plus
    /// twice the loss rate, at most 35%.
    ///
    /// When the encoder can't keep up at this bitrate, the picture also gets smaller (`ResolutionLadder`). Each change
    /// is a new encoder session, so a keyframe, and is announced with `streamStarted`.
    func adapt(to report: LossReport) {
      let now = Clock.now()
      let queue = Int(report.queueDelayMs)
      let loss = report.lossRate
      let (bitrate, parity, encoder, changed) = lock.withLock {
        () -> (Int, Double, (any VideoEncoder)?, Bool) in
        let ceiling = self.ceiling
        if self.bitrate == 0 { self.bitrate = encoder?.settings.bitrate ?? ceiling }
        let old = self.bitrate
        queuedSeconds = queue >= 60 ? queuedSeconds + 1 : 0
        if loss > 0.08 || queuedSeconds >= 2 {
          calmSeconds = 0
          if now - lastDecrease > 900_000 {
            self.bitrate = max(2_000_000, Int(Double(self.bitrate) * 0.8))
            lastDecrease = now
          }
        } else if loss < 0.03, queue < 40 {
          calmSeconds += 1
          if calmSeconds >= 2 {
            self.bitrate = min(ceiling, Int(Double(self.bitrate) * 1.15))
            calmSeconds = 0
          }
        } else {
          calmSeconds = 0
        }
        self.parity = min(0.35, 0.1 + loss * 2)
        stepResolution()
        return (self.bitrate, self.parity, encoder, self.bitrate != old)
      }
      if changed { encoder?.setBitrate(bitrate) }
      remoteLog(
        "host",
        String(
          format: "loss %.1f%% queue %d ms rtt %d ms, %d repaired %d lost, %d resent datagrams → %.1f Mbps, parity %.0f%%",
          loss * 100, queue, report.roundTripMs, report.repairedFrames, report.lostFrames,
          lock.withLock { () -> Int in defer { resentPackets = 0 }; return resentPackets }, Double(bitrate) / 1_000_000,
          parity * 100))
    }

    /// Moves the resolution a step when the encoder goes hungry or has room again (under `lock`, once a second).
    private func stepResolution() {
      let (submitted, encoded) = (submittedFrames, encodedFrames)
      submittedFrames = 0
      encodedFrames = 0
      guard host.configuration.scalesResolution, let size = captureSize,
        let scale = ladder.second(
          bitrate: bitrate, submitted: submitted, encoded: encoded, width: size.width, height: size.height)
      else { return }
      let (w, h) = ResolutionLadder.size(width: size.width, height: size.height, scale: scale)
      remoteLog(
        "host",
        String(
          format: "%.1f Mbps, %d of %d frames encoded: resolution %d×%d", Double(bitrate) / 1_000_000, encoded,
          submitted, w, h))
    }

    func send(_ message: ControlMessage) {
      connection.sendMessage(message.encoded())
    }

    func close() {
      remoteLog("host", "closing the session")
      connection.close()
    }

    /// The user removed this viewer: it stops counting as approved first, so nothing it sends counts any more and it
    /// can't come back to this session over another link, which a closed link alone waits a few seconds for.
    func remove(reason: String? = nil) {
      send(.bye(reason: reason ?? "\(host.configuration.deviceName) removed this device."))
      lock.withLock { approved = false }
      close()
      teardown()
    }

    func teardown() {
      let (source, encoder): ((any CaptureSource)?, (any VideoEncoder)?) = lock.withLock {
        guard !closed else { return (nil, nil) }
        closed = true
        defer { self.source = nil; self.encoder = nil }
        return (self.source, self.encoder)
      }
      withdrawRequest()
      pacer.stop()
      lock.withLock { forwarder = nil }
      encoder?.invalidate()
      #if canImport(VideoToolbox)
      scaler.invalidate()
      #endif
      releaseHeldInput(source)
      if let source { Task { await source.stop() } }
      host.ended(self)
    }

    /// What this viewer held down on the host's own pointer and keyboard comes up.
    private func releaseHeldInput(_ held: (any CaptureSource)? = nil) {
      #if os(macOS)
      let source = held ?? lock.withLock { self.source }
      if let geometry = source?.geometry, geometry.processID == nil || currentInputMode == .localMouse {
        (host.injector as? DisplayInjector)?.releaseAll(into: geometry)
        (host.injector as? MacInputInjector)?.display.releaseAll(into: geometry)
      }
      #endif
    }
  }
}

public enum RemoteHostError: Error {
  /// No video encoder on this platform: the app has to pass one.
  case noEncoder
}
