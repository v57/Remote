import Foundation

// The wire protocol: little-endian, a tag byte per message. Control messages travel on the reliable channel,
// video fragments in datagrams (Media.swift).

public enum VideoCodec: UInt8, Sendable, CaseIterable {
  case h264 = 1
  case hevc = 2
  case av1 = 3
}

public enum Role: UInt8, Sendable {
  case host = 1
  case viewer = 2
}

public struct Hello: Sendable, Equatable {
  /// 2: video datagrams with FEC (kind 0x02), LTR acknowledgements, loss reports, link addresses and NACKs.
  /// 3: stream ids (several streams per viewer), viewer stream settings, viewports, window lists and choices.
  /// 4: jobs (the agent tools: exact stills, frame sheets, elements, Ideas/Remote Agents.md) and agent tokens.
  /// 5: pairing v2 (Ideas/Security/design.md): viewers verify the host, a code from committed nonces or device keys
  /// from a shared vault, the agent token never leaves as itself, and approvals carry a `Grant`.
  public static let protocolVersion: UInt16 = 5

  public var version: UInt16
  public var role: Role
  public var deviceName: String
  /// Codecs this side can decode (viewer) or encode (host).
  public var codecs: [VideoCodec]
  /// The viewer's preferred longest side and frame rate.
  public var maxDimension: UInt16
  public var maxFPS: UInt8
  /// Which of this viewer's streams the connection carries: the same id over another link moves that stream there,
  /// a new id is one more stream (another window).
  public var streamID: UInt64
  /// The window the viewer wants (0: whatever the host shares).
  public var window: UInt32
  /// Proof of a secret the host was told to accept (its agent token, `AgentToken.viewerProof`): a viewer that knows
  /// it is approved without asking, so a rebuilt remote-cli (a new identity each build) runs unattended. The token
  /// itself never goes out, so a host that doesn't know it learns nothing it can use. Empty: none.
  public var tokenProof: Data
  /// The viewer doesn't know this host yet: it won't believe an approval until the user compared the code here too,
  /// so the host shows the code and waits for `PairingState.viewerConfirmed` before it streams.
  public var needsCode: Bool
  /// The hash that commits this viewer to its fingerprint and a random nonce (`PairingCode.commitment`), which it
  /// reveals only after the host committed too.
  public var commitment: Data
  /// This device's key from a vault it may share with the host, signing both certificates (`DeviceProof.message`):
  /// a host that knows the key lets it in without a code. Nil: no device key here.
  public var deviceProof: DeviceProof?
  /// The viewer starts with the video paused (an agent's jobs take their own pictures): the host announces the
  /// stream without capturing it until the viewer shows a viewport. A host that doesn't know it streams as usual.
  public var paused: Bool

  public init(
    version: UInt16 = Hello.protocolVersion, role: Role, deviceName: String, codecs: [VideoCodec],
    maxDimension: UInt16 = 2560, maxFPS: UInt8 = 60, streamID: UInt64 = 0, window: UInt32 = 0, tokenProof: Data = Data(),
    needsCode: Bool = false, commitment: Data = Data(), deviceProof: DeviceProof? = nil, paused: Bool = false
  ) {
    self.version = version
    self.role = role
    self.deviceName = deviceName
    self.codecs = codecs
    self.maxDimension = maxDimension
    self.maxFPS = maxFPS
    self.streamID = streamID
    self.window = window
    self.tokenProof = tokenProof
    self.needsCode = needsCode
    self.commitment = commitment
    self.deviceProof = deviceProof
    self.paused = paused
  }
}

/// What the viewer asks of a stream; 0 means automatic (the host adapts it, or uses its default).
public struct StreamSettings: Sendable, Equatable {
  /// The longest side of the picture in pixels.
  public var maxDimension: UInt16
  /// The highest bitrate, bits per second; the host still adapts below it.
  public var maxBitrate: UInt32
  public var fps: UInt8
  public var codec: VideoCodec?

  public static let automatic = StreamSettings(maxDimension: 0, maxBitrate: 0, fps: 0, codec: nil)

  public init(maxDimension: UInt16 = 0, maxBitrate: UInt32 = 0, fps: UInt8 = 0, codec: VideoCodec? = nil) {
    self.maxDimension = maxDimension
    self.maxBitrate = maxBitrate
    self.fps = fps
    self.codec = codec
  }
}

/// A window on the host a viewer can pick.
public struct WindowInfo: Sendable, Equatable, Identifiable {
  public var id: UInt32
  public var app: String
  public var title: String
  public var width: UInt16
  public var height: UInt16

  public init(id: UInt32, app: String, title: String, width: UInt16, height: UInt16) {
    self.id = id
    self.app = app
    self.title = title
    self.width = width
    self.height = height
  }
}

/// A device's key (raw P-256) and its signature over the session's two certificates.
public struct DeviceProof: Sendable, Equatable {
  public var publicKey: Data
  public var signature: Data

  public init(publicKey: Data, signature: Data) {
    self.publicKey = publicKey
    self.signature = signature
  }

  /// What a device signs: which side it is, its own certificate and the peer's. Only this device's key can say so,
  /// and only the holder of that certificate can use it: a device in the middle shows other certificates.
  public static func message(side: Role, signer: String, peer: String) -> Data {
    var w = WireWriter()
    w.string("v57.remote.device-proof.1")
    w.u8(side.rawValue)
    w.string(signer)
    w.string(peer)
    return w.data
  }
}

/// The pairing's steps. A code comes from a commitment each way (`Hello.commitment`, then `commit`), and only then
/// each side's nonce (`reveal`: the viewer's first, the host's after it), so neither can choose its nonce or its
/// certificate after seeing the other's: nothing tried ahead of time helps, and a device in the middle has one chance
/// in a million per try. Each side works the code out for itself.
public enum PairingState: Sendable, Equatable {
  /// Host → viewer: the host's commitment, sent when it needs a code. The viewer answers with its nonce.
  case commit(Data)
  /// The sender's nonce: viewer → host after `commit`, host → viewer once the viewer's matched its commitment.
  case reveal(Data)
  /// Viewer → host: a code after all (an approval arrived that this device can't verify any other way).
  case codeNeeded
  /// Host → viewer: the host's device key, for a viewer whose device key it recognized.
  case hostProof(DeviceProof)
  /// The host lets this viewer in. `tokenProof`: the host proves it knows the agent token too
  /// (`AgentToken.hostProof`), which is as good as the code for a viewer that sent one; empty otherwise.
  case approved(grant: Grant, tokenProof: Data)
  case denied
  /// Viewer → host: this viewer believes it reached the right host (`Hello.needsCode`), so the stream can start.
  case viewerConfirmed
  /// Host → viewer: the user changed what this viewer may do, during the session.
  case grantChanged(Grant)
}

/// What a viewer may do on a host. The host decides and enforces it for every message (`allows`); the viewer only
/// hears it, to show it.
public struct Grant: Sendable, Hashable, Codable {
  /// See the picture and have a say over the stream (its size, viewport, window).
  public var view: Bool
  /// Send input, and choose how it goes in.
  public var input: Bool
  /// Run jobs (the agent tools). A job's own input takes `input` too, and host tools both.
  public var jobs: Bool
  /// Works with nobody at the host. Off: only while someone is there (`RemoteHost.isAttended`).
  public var unattended: Bool
  /// When it ends, in seconds since 1970 (0: it doesn't).
  public var expires: UInt64

  public init(view: Bool, input: Bool, jobs: Bool, unattended: Bool, expires: UInt64 = 0) {
    self.view = view
    self.input = input
    self.jobs = jobs
    self.unattended = unattended
    self.expires = expires
  }

  public static let fullControl = Grant(view: true, input: true, jobs: true, unattended: true)
  public static let viewOnly = Grant(view: true, input: false, jobs: false, unattended: true)
  /// A viewer's until it's approved.
  public static let nothing = Grant(view: false, input: false, jobs: false, unattended: false)

  public var isExpired: Bool { expires != 0 && UInt64(Date().timeIntervalSince1970) >= expires }

  /// Whether a viewer holding this grant may send this message. No default case on purpose: a new message has to say
  /// what it takes.
  public func allows(_ message: ControlMessage) -> Bool {
    switch message {
    case .hello, .pairing, .ping, .pong, .bye: true
    case .requestKeyframe, .ackLTR, .lossReport, .nack, .streamSettings, .viewport, .screen, .listWindows,
      .selectWindow:
      view
    case .input, .inputMode: input
    case .job: jobs && view
    case .streamStarted, .links, .windows, .jobData, .jobResult: false  // only a host sends these
    }
  }
}

public struct StreamInfo: Sendable, Equatable {
  public var codec: VideoCodec
  /// The encoded picture (a zoomed-in region, or a scaled-down whole).
  public var width: UInt16
  public var height: UInt16
  public var fps: UInt8
  public var bitrate: UInt32
  /// The whole source's size (points), for its shape and to place a region in it.
  public var sourceWidth: UInt16
  public var sourceHeight: UInt16
  /// The window shown (0: a display or a test pattern), and its name.
  public var window: UInt32
  public var title: String

  public init(
    codec: VideoCodec, width: UInt16, height: UInt16, fps: UInt8, bitrate: UInt32, sourceWidth: UInt16 = 0,
    sourceHeight: UInt16 = 0, window: UInt32 = 0, title: String = ""
  ) {
    self.codec = codec
    self.width = width
    self.height = height
    self.fps = fps
    self.bitrate = bitrate
    self.sourceWidth = sourceWidth == 0 ? width : sourceWidth
    self.sourceHeight = sourceHeight == 0 ? height : sourceHeight
    self.window = window
    self.title = title
  }
}

public enum MouseButton: UInt8, Sendable {
  case left = 0
  case right = 1
  case middle = 2
}

public struct KeyModifiers: OptionSet, Sendable, Hashable {
  public let rawValue: UInt8
  public init(rawValue: UInt8) { self.rawValue = rawValue }
  public static let shift = KeyModifiers(rawValue: 1 << 0)
  public static let control = KeyModifiers(rawValue: 1 << 1)
  public static let option = KeyModifiers(rawValue: 1 << 2)
  public static let command = KeyModifiers(rawValue: 1 << 3)
  public static let capsLock = KeyModifiers(rawValue: 1 << 4)
}

public enum InputEvent: Sendable, Equatable {
  /// Normalized to the streamed surface, 0...1.
  case pointerMove(x: Float, y: Float)
  case pointerButton(MouseButton, down: Bool, x: Float, y: Float, clicks: UInt8)
  /// Points, with the sign of a macOS scroll event: positive y moves the content down. `phase` places it in a
  /// trackpad gesture (fingers down, moving, lifted) or the momentum after it, which apps use to glide and bounce.
  case scroll(dx: Float, dy: Float, continuous: Bool, phase: ScrollPhase = .none)
  /// A USB HID keyboard usage (page 7), so keys mean positions, not characters.
  case key(usage: UInt16, down: Bool, modifiers: KeyModifiers)
  /// Committed text (soft keyboards, input methods).
  case text(String)
}

public struct LossReport: Sendable, Equatable {
  /// Video shards that should have arrived, and those that did.
  public var expectedShards: UInt32
  public var receivedShards: UInt32
  /// Frames rebuilt from parity, and frames lost anyway.
  public var repairedFrames: UInt16
  public var lostFrames: UInt16
  /// The latest round trip of the control stream in milliseconds (0 when unknown).
  public var roundTripMs: UInt16
  /// How much longer than usual frames took to arrive over the last second (median, milliseconds): frame arrival
  /// time less capture time, against its lowest value in the last ten seconds. It grows when the link queues, and is
  /// steadier than the round trip, which swings by 100 ms on Wi-Fi even when idle.
  public var queueDelayMs: UInt16

  public init(
    expectedShards: UInt32, receivedShards: UInt32, repairedFrames: UInt16, lostFrames: UInt16, roundTripMs: UInt16 = 0,
    queueDelayMs: UInt16 = 0
  ) {
    self.expectedShards = expectedShards
    self.receivedShards = receivedShards
    self.repairedFrames = repairedFrames
    self.lostFrames = lostFrames
    self.roundTripMs = roundTripMs
    self.queueDelayMs = queueDelayMs
  }

  /// The share of shards lost, 0...1.
  public var lossRate: Double {
    expectedShards == 0 ? 0 : max(0, Double(expectedShards) - Double(receivedShards)) / Double(expectedShards)
  }
}

public struct HostLinks: Sendable, Equatable {
  /// The UDP port the host listens on.
  public var port: UInt16
  /// Link-local IPv6 addresses of the host's wired interfaces, without a scope (the viewer adds its own interface).
  public var addresses: [String]

  public init(port: UInt16, addresses: [String]) {
    self.port = port
    self.addresses = addresses
  }
}

/// Shards the viewer is missing: `block` 255 means every block of the frame (it saw none of it), and no `shards`
/// means the whole block.
public struct NackEntry: Sendable, Equatable {
  public static let wholeFrame: UInt8 = 255
  public var frame: UInt32
  public var block: UInt8
  public var shards: [UInt8]

  public init(frame: UInt32, block: UInt8, shards: [UInt8] = []) {
    self.frame = frame
    self.block = block
    self.shards = shards
  }
}

/// Where a scroll event sits in a trackpad gesture.
public enum ScrollPhase: UInt8, Sendable {
  /// A mouse wheel, or a source that doesn't say.
  case none = 0
  case began, changed, ended, cancelled
  /// The glide after the fingers lift.
  case momentumBegan, momentum, momentumEnded
}

/// One command line of the job language (RemoteInspect's `Job`), run by the host on the viewer's behalf.
public struct JobRequest: Sendable, Equatable {
  public var id: UInt32
  public var command: String
  public init(id: UInt32, command: String) {
    self.id = id
    self.command = command
  }
}

/// A piece of a job's output file `part` (an index into the result's parts): `bytes` at `offset` of `total`.
/// The host sends every part before the result, in pieces small enough to let other messages through.
public struct JobData: Sendable, Equatable {
  public var id: UInt32
  public var part: UInt8
  public var offset: UInt32
  public var total: UInt32
  public var bytes: Data
  public init(id: UInt32, part: UInt8, offset: UInt32, total: UInt32, bytes: Data) {
    self.id = id
    self.part = part
    self.offset = offset
    self.total = total
    self.bytes = bytes
  }
}

/// How a job ended: its text output (one line per fact, as remote-cli prints them) and the files it made, in order
/// ("page-1.png", "audio.wav", "elements.json").
public struct JobResult: Sendable, Equatable {
  public struct Part: Sendable, Equatable {
    public var name: String
    public var size: UInt32
    public init(name: String, size: UInt32) {
      self.name = name
      self.size = size
    }
  }
  public var id: UInt32
  public var ok: Bool
  public var text: String
  public var parts: [Part]
  public init(id: UInt32, ok: Bool, text: String, parts: [Part] = []) {
    self.id = id
    self.ok = ok
    self.text = text
    self.parts = parts
  }
}

/// How a host puts a viewer's input into a shared window. `background` sends it to the window's app alone: the user
/// keeps the Mac's pointer and the app stays where it is, but nothing reacts to hover (AppKit follows the real
/// pointer). `localMouse` brings the window forward and moves the host's own pointer and keyboard as someone at the
/// Mac would, so hover, tooltips and drags work, and the person at the Mac sees it happen.
public enum InputMode: UInt8, Sendable, CaseIterable {
  case background = 0
  case localMouse = 1
}

public enum ControlMessage: Sendable, Equatable {
  case hello(Hello)
  case pairing(PairingState)
  case streamStarted(StreamInfo)
  /// The viewer lost a frame: the host sends a recovery point (a refresh from an acknowledged long-term reference
  /// when it has one, otherwise a keyframe).
  case requestKeyframe
  /// The viewer has the long-term reference carried by this frame (its index; the host maps it to the encoder's
  /// token, and ignores frames from before its latest keyframe).
  case ackLTR(UInt32)
  /// What the viewer received over the last second, so the host can tune error correction.
  case lossReport(LossReport)
  /// The host's addresses on wired links (link-local IPv6, such as the USB link to an iPad), for a viewer that is
  /// connected over Wi-Fi to move to the cable.
  case links(HostLinks)
  /// Resend these shards: a frame that lost more than its parity can still arrive in a round trip, instead of
  /// costing a recovery frame.
  case nack([NackEntry])
  /// The viewer's settings for this stream (resolution, bitrate cap, frame rate, codec).
  case streamSettings(StreamSettings)
  /// The part of the source the viewer shows: only that is sent, at full detail. Empty pauses the stream.
  case viewport(NormalizedRect)
  /// The longest side, in pixels, of the screen the viewer shows the stream on now (viewer → host), in place of
  /// `Hello.maxDimension`: a foldable phone's lit screen changes, and a window moves to another display. A host from
  /// before this message drops it and keeps the hello's size.
  case screen(maxDimension: UInt16)
  /// The viewer asks which windows it may pick; the host answers with `windows` (empty when it shares one thing).
  case listWindows
  case windows([WindowInfo])
  /// Show this window in this stream instead.
  case selectWindow(UInt32)
  case input(InputEvent)
  /// The viewer asks for an input mode for its session (viewer → host); the mode the host uses for it, after a
  /// request and when the stream starts (host → viewer). A host that can't drive its pointer answers `background`.
  case inputMode(InputMode)
  case ping(UInt64)
  case pong(UInt64)
  /// A job for the host (viewer → host), its output files in parts, and its result (host → viewer).
  case job(JobRequest)
  case jobData(JobData)
  case jobResult(JobResult)
  /// Ending the session; `reason` is shown to the user (empty for a plain goodbye).
  case bye(reason: String)
}

// MARK: - Encoding

public struct WireWriter {
  public private(set) var data = Data()
  public init() {}

  public mutating func u8(_ v: UInt8) { data.append(v) }
  public mutating func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
  public mutating func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
  public mutating func u64(_ v: UInt64) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
  public mutating func f32(_ v: Float) { u32(v.bitPattern) }
  /// A normalized rectangle as four 16-bit fractions.
  public mutating func rect(_ r: NormalizedRect) {
    for v in [r.x, r.y, r.width, r.height] { u16(UInt16((min(max(v, 0), 1) * 65_535).rounded())) }
  }
  public mutating func bool(_ v: Bool) { u8(v ? 1 : 0) }
  public mutating func bytes(_ d: Data) { data.append(d) }
  /// Bytes with a 16-bit length prefix (nonces, hashes, signatures).
  public mutating func blob(_ d: Data) {
    u16(UInt16(min(d.count, Int(UInt16.max))))
    data.append(d.prefix(Int(UInt16.max)))
  }
  /// A device key and signature; none has an empty key.
  public mutating func proof(_ proof: DeviceProof?) {
    blob(proof?.publicKey ?? Data())
    blob(proof?.signature ?? Data())
  }
  public mutating func grant(_ grant: Grant) {
    u8((grant.view ? 1 : 0) | (grant.input ? 2 : 0) | (grant.jobs ? 4 : 0) | (grant.unattended ? 8 : 0))
    u64(grant.expires)
  }
  /// A string with a 32-bit length prefix, for text that can run long (a job's output).
  public mutating func longString(_ s: String) {
    let utf8 = Data(s.utf8)
    u32(UInt32(utf8.count))
    data.append(utf8)
  }
  /// A string with a 16-bit length prefix.
  public mutating func string(_ s: String) {
    let utf8 = Data(s.utf8.prefix(Int(UInt16.max)))
    u16(UInt16(utf8.count))
    data.append(utf8)
  }
}

public enum WireError: Error, Equatable {
  case truncated
  case unknownTag(UInt8)
  case invalidValue
}

public struct WireReader {
  let data: Data
  public private(set) var offset: Int

  public init(_ data: Data) {
    self.data = data
    self.offset = data.startIndex
  }

  public var remaining: Int { data.endIndex - offset }

  mutating func take(_ n: Int) throws -> Data {
    guard n >= 0, remaining >= n else { throw WireError.truncated }
    defer { offset += n }
    return data[offset..<offset + n]
  }

  mutating func integer<T: FixedWidthInteger>(_: T.Type) throws -> T {
    let bytes = try take(MemoryLayout<T>.size)
    var value = T.zero
    for (i, b) in bytes.enumerated() { value |= T(b) << (8 * i) }
    return value
  }

  public mutating func u8() throws -> UInt8 { try integer(UInt8.self) }
  public mutating func u16() throws -> UInt16 { try integer(UInt16.self) }
  public mutating func u32() throws -> UInt32 { try integer(UInt32.self) }
  public mutating func u64() throws -> UInt64 { try integer(UInt64.self) }
  public mutating func f32() throws -> Float { Float(bitPattern: try u32()) }
  public mutating func rect() throws -> NormalizedRect {
    let v = try (0..<4).map { _ in Double(try u16()) / 65_535 }
    return NormalizedRect(x: v[0], y: v[1], width: v[2], height: v[3])
  }
  public mutating func bool() throws -> Bool { try u8() != 0 }
  public mutating func bytes(_ n: Int) throws -> Data { try take(n) }
  public mutating func blob() throws -> Data { Data(try take(Int(try u16()))) }
  public mutating func proof() throws -> DeviceProof? {
    let (key, signature) = (try blob(), try blob())
    return key.isEmpty ? nil : DeviceProof(publicKey: key, signature: signature)
  }
  public mutating func grant() throws -> Grant {
    let bits = try u8()
    return Grant(
      view: bits & 1 != 0, input: bits & 2 != 0, jobs: bits & 4 != 0, unattended: bits & 8 != 0, expires: try u64())
  }
  public mutating func rest() -> Data { (try? take(remaining)) ?? Data() }
  public mutating func longString() throws -> String {
    let n = Int(try u32())
    return String(decoding: try take(n), as: UTF8.self)
  }
  public mutating func string() throws -> String {
    let n = Int(try u16())
    return String(decoding: try take(n), as: UTF8.self)
  }
}

extension ControlMessage {
  enum Tag: UInt8 {
    case hello = 1, pairing, streamStarted, requestKeyframe, input, ping, pong, bye, ackLTR, lossReport, links, nack, streamSettings, viewport, listWindows, windows,
      selectWindow, job, jobData, jobResult, inputMode, screen
  }

  public func encoded() -> Data {
    var w = WireWriter()
    switch self {
    case .hello(let h):
      w.u8(Tag.hello.rawValue)
      w.u16(h.version)
      w.u8(h.role.rawValue)
      w.string(h.deviceName)
      w.u8(UInt8(h.codecs.count))
      for c in h.codecs { w.u8(c.rawValue) }
      w.u16(h.maxDimension)
      w.u8(h.maxFPS)
      w.u64(h.streamID)
      w.u32(h.window)
      w.blob(h.tokenProof)
      w.bool(h.needsCode)
      w.blob(h.commitment)
      w.proof(h.deviceProof)
      w.bool(h.paused)
    case .pairing(let p):
      w.u8(Tag.pairing.rawValue)
      switch p {
      case .commit(let hash): w.u8(0); w.blob(hash)
      case .approved(let grant, let tokenProof): w.u8(1); w.grant(grant); w.blob(tokenProof)
      case .denied: w.u8(2)
      case .viewerConfirmed: w.u8(3)
      case .reveal(let nonce): w.u8(4); w.blob(nonce)
      case .codeNeeded: w.u8(5)
      case .hostProof(let proof): w.u8(6); w.proof(proof)
      case .grantChanged(let grant): w.u8(7); w.grant(grant)
      }
    case .streamStarted(let s):
      w.u8(Tag.streamStarted.rawValue)
      w.u8(s.codec.rawValue)
      w.u16(s.width)
      w.u16(s.height)
      w.u8(s.fps)
      w.u32(s.bitrate)
      w.u16(s.sourceWidth)
      w.u16(s.sourceHeight)
      w.u32(s.window)
      w.string(s.title)
    case .streamSettings(let settings):
      w.u8(Tag.streamSettings.rawValue)
      w.u16(settings.maxDimension)
      w.u32(settings.maxBitrate)
      w.u8(settings.fps)
      w.u8(settings.codec?.rawValue ?? 0)
    case .viewport(let rect):
      w.u8(Tag.viewport.rawValue)
      w.rect(rect)
    case .screen(let maxDimension):
      w.u8(Tag.screen.rawValue)
      w.u16(maxDimension)
    case .listWindows:
      w.u8(Tag.listWindows.rawValue)
    case .windows(let list):
      w.u8(Tag.windows.rawValue)
      w.u16(UInt16(min(list.count, Int(UInt16.max))))
      for window in list.prefix(Int(UInt16.max)) {
        w.u32(window.id)
        w.string(window.app)
        w.string(window.title)
        w.u16(window.width)
        w.u16(window.height)
      }
    case .selectWindow(let id):
      w.u8(Tag.selectWindow.rawValue)
      w.u32(id)
    case .requestKeyframe:
      w.u8(Tag.requestKeyframe.rawValue)
    case .ackLTR(let token):
      w.u8(Tag.ackLTR.rawValue)
      w.u32(token)
    case .lossReport(let report):
      w.u8(Tag.lossReport.rawValue)
      w.u32(report.expectedShards)
      w.u32(report.receivedShards)
      w.u16(report.repairedFrames)
      w.u16(report.lostFrames)
      w.u16(report.roundTripMs)
      w.u16(report.queueDelayMs)
    case .nack(let entries):
      w.u8(Tag.nack.rawValue)
      w.u8(UInt8(min(entries.count, 255)))
      for e in entries.prefix(255) {
        w.u32(e.frame)
        w.u8(e.block)
        w.u8(UInt8(min(e.shards.count, 255)))
        for s in e.shards.prefix(255) { w.u8(s) }
      }
    case .links(let links):
      w.u8(Tag.links.rawValue)
      w.u16(links.port)
      w.u8(UInt8(min(links.addresses.count, 255)))
      for a in links.addresses.prefix(255) { w.string(a) }
    case .input(let e):
      w.u8(Tag.input.rawValue)
      e.encode(into: &w)
    case .ping(let t):
      w.u8(Tag.ping.rawValue)
      w.u64(t)
    case .pong(let t):
      w.u8(Tag.pong.rawValue)
      w.u64(t)
    case .bye(let reason):
      w.u8(Tag.bye.rawValue)
      w.string(reason)
    case .job(let job):
      w.u8(Tag.job.rawValue)
      w.u32(job.id)
      w.longString(job.command)
    case .jobData(let part):
      w.u8(Tag.jobData.rawValue)
      w.u32(part.id)
      w.u8(part.part)
      w.u32(part.offset)
      w.u32(part.total)
      w.u32(UInt32(part.bytes.count))
      w.bytes(part.bytes)
    case .inputMode(let mode):
      w.u8(Tag.inputMode.rawValue)
      w.u8(mode.rawValue)
    case .jobResult(let result):
      w.u8(Tag.jobResult.rawValue)
      w.u32(result.id)
      w.bool(result.ok)
      w.longString(result.text)
      w.u8(UInt8(min(result.parts.count, 255)))
      for part in result.parts.prefix(255) {
        w.string(part.name)
        w.u32(part.size)
      }
    }
    return w.data
  }

  public init(decoding data: Data) throws {
    var r = WireReader(data)
    let raw = try r.u8()
    guard let tag = Tag(rawValue: raw) else { throw WireError.unknownTag(raw) }
    switch tag {
    case .hello:
      let version = try r.u16()
      guard let role = Role(rawValue: try r.u8()) else { throw WireError.invalidValue }
      let name = try r.string()
      let count = Int(try r.u8())
      var codecs: [VideoCodec] = []
      for _ in 0..<count { if let c = VideoCodec(rawValue: try r.u8()) { codecs.append(c) } }
      self = .hello(
        Hello(
          version: version, role: role, deviceName: name, codecs: codecs, maxDimension: try r.u16(), maxFPS: try r.u8(),
          streamID: try r.u64(), window: try r.u32(), tokenProof: try r.blob(), needsCode: try r.bool(),
          commitment: try r.blob(), deviceProof: try r.proof(), paused: try r.bool()))
    case .pairing:
      switch try r.u8() {
      case 0: self = .pairing(.commit(try r.blob()))
      case 1:
        let grant = try r.grant()
        self = .pairing(.approved(grant: grant, tokenProof: try r.blob()))
      case 2: self = .pairing(.denied)
      case 3: self = .pairing(.viewerConfirmed)
      case 4: self = .pairing(.reveal(try r.blob()))
      case 5: self = .pairing(.codeNeeded)
      case 6:
        guard let proof = try r.proof() else { throw WireError.invalidValue }
        self = .pairing(.hostProof(proof))
      case 7: self = .pairing(.grantChanged(try r.grant()))
      default: throw WireError.invalidValue
      }
    case .streamStarted:
      guard let codec = VideoCodec(rawValue: try r.u8()) else { throw WireError.invalidValue }
      self = .streamStarted(
        StreamInfo(
          codec: codec, width: try r.u16(), height: try r.u16(), fps: try r.u8(), bitrate: try r.u32(),
          sourceWidth: try r.u16(), sourceHeight: try r.u16(), window: try r.u32(), title: try r.string()))
    case .streamSettings:
      let dimension = try r.u16()
      let bitrate = try r.u32()
      let fps = try r.u8()
      let codec = VideoCodec(rawValue: try r.u8())
      self = .streamSettings(StreamSettings(maxDimension: dimension, maxBitrate: bitrate, fps: fps, codec: codec))
    case .viewport: self = .viewport(try r.rect())
    case .screen: self = .screen(maxDimension: try r.u16())
    case .listWindows: self = .listWindows
    case .windows:
      var list: [WindowInfo] = []
      for _ in 0..<Int(try r.u16()) {
        list.append(
          WindowInfo(id: try r.u32(), app: try r.string(), title: try r.string(), width: try r.u16(), height: try r.u16()))
      }
      self = .windows(list)
    case .selectWindow: self = .selectWindow(try r.u32())
    case .requestKeyframe: self = .requestKeyframe
    case .ackLTR: self = .ackLTR(try r.u32())
    case .lossReport:
      self = .lossReport(
        LossReport(
          expectedShards: try r.u32(), receivedShards: try r.u32(), repairedFrames: try r.u16(), lostFrames: try r.u16(),
          roundTripMs: try r.u16(), queueDelayMs: try r.u16()))
    case .nack:
      var entries: [NackEntry] = []
      for _ in 0..<Int(try r.u8()) {
        let frame = try r.u32()
        let block = try r.u8()
        var shards: [UInt8] = []
        for _ in 0..<Int(try r.u8()) { shards.append(try r.u8()) }
        entries.append(NackEntry(frame: frame, block: block, shards: shards))
      }
      self = .nack(entries)
    case .links:
      let port = try r.u16()
      let count = Int(try r.u8())
      var addresses: [String] = []
      for _ in 0..<count { addresses.append(try r.string()) }
      self = .links(HostLinks(port: port, addresses: addresses))
    case .input: self = .input(try InputEvent(from: &r))
    case .ping: self = .ping(try r.u64())
    case .pong: self = .pong(try r.u64())
    case .bye: self = .bye(reason: r.remaining > 0 ? try r.string() : "")
    case .job: self = .job(JobRequest(id: try r.u32(), command: try r.longString()))
    case .jobData:
      let (id, part, offset, total) = (try r.u32(), try r.u8(), try r.u32(), try r.u32())
      self = .jobData(JobData(id: id, part: part, offset: offset, total: total, bytes: try r.bytes(Int(try r.u32()))))
    case .jobResult:
      let (id, ok, text) = (try r.u32(), try r.bool(), try r.longString())
      var parts: [JobResult.Part] = []
      for _ in 0..<Int(try r.u8()) { parts.append(JobResult.Part(name: try r.string(), size: try r.u32())) }
      self = .jobResult(JobResult(id: id, ok: ok, text: text, parts: parts))
    case .inputMode:
      guard let mode = InputMode(rawValue: try r.u8()) else { throw WireError.invalidValue }
      self = .inputMode(mode)
    }
  }
}

extension InputEvent {
  func encode(into w: inout WireWriter) {
    switch self {
    case .pointerMove(let x, let y):
      w.u8(1); w.f32(x); w.f32(y)
    case .pointerButton(let b, let down, let x, let y, let clicks):
      w.u8(2); w.u8(b.rawValue); w.bool(down); w.f32(x); w.f32(y); w.u8(clicks)
    case .scroll(let dx, let dy, let continuous, let phase):
      w.u8(3); w.f32(dx); w.f32(dy); w.bool(continuous); w.u8(phase.rawValue)
    case .key(let usage, let down, let modifiers):
      w.u8(4); w.u16(usage); w.bool(down); w.u8(modifiers.rawValue)
    case .text(let s):
      w.u8(5); w.string(s)
    }
  }

  init(from r: inout WireReader) throws {
    switch try r.u8() {
    case 1: self = .pointerMove(x: try r.f32(), y: try r.f32())
    case 2:
      guard let b = MouseButton(rawValue: try r.u8()) else { throw WireError.invalidValue }
      self = .pointerButton(b, down: try r.bool(), x: try r.f32(), y: try r.f32(), clicks: try r.u8())
    case 3:
      let (dx, dy, continuous) = (try r.f32(), try r.f32(), try r.bool())
      let phase = r.remaining > 0 ? ScrollPhase(rawValue: try r.u8()) ?? .none : .none
      self = .scroll(dx: dx, dy: dy, continuous: continuous, phase: phase)
    case 4: self = .key(usage: try r.u16(), down: try r.bool(), modifiers: KeyModifiers(rawValue: try r.u8()))
    case 5: self = .text(try r.string())
    default: throw WireError.invalidValue
    }
  }
}
