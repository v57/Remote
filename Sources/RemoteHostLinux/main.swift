import Foundation
import RemoteCore
import RemoteKit
import CRemoteLinux
import RemoteLinux
import RemoteTransport

/// Shares this Linux desktop (X11) with Remote viewers on the Mac, iPhone, iPad and Windows.
///
///     RemoteHostLinux [--port 47990] [--window <title or app> | --windows | --desktop] [--approve-all] [--no-advertise]
///                       [--fps 30] [--bitrate 8000000] [--max-dimension 1920] [--list]
///                       [--token <secret>] [--host-tools]
///
/// `--windows` (the default) lets viewers pick windows, each its own stream; `--window` shares one; `--desktop` the
/// whole screen. A viewer that isn't paired yet shows a code: type y and Enter here to let it in, or pass
/// `--approve-all` (a test VM). `--token` (or REMOTE_TOKEN) lets agents in that send it; `--host-tools` lets their
/// jobs launch and quit apps and read their output. Needs the desktop's X display: DISPLAY (and XAUTHORITY) as the
/// session sets them.

let arguments = CommandLine.arguments.dropFirst()
@MainActor func value(_ name: String) -> String? {
  guard let i = arguments.firstIndex(of: name), arguments.index(after: i) < arguments.endIndex else { return nil }
  return arguments[arguments.index(after: i)]
}
let port = value("--port").flatMap { UInt16($0) } ?? 47990
let fps = value("--fps").flatMap { Int($0) } ?? 30
let bitrate = value("--bitrate").flatMap { Int($0) } ?? 8_000_000
let maxDimension = value("--max-dimension").flatMap { Int($0) } ?? 1920
let approvesEveryone = arguments.contains("--approve-all")

rl_line_buffer_stdout()

if arguments.contains("--list") {
  for window in X11Windows.list() { print("\(window.id)\t\(window.app)\t\(window.title)\t\(window.width)×\(window.height)") }
  exit(0)
}

let deviceName = ProcessInfo.processInfo.hostName
do {
  try LinuxQUIC.open()
} catch {
  print("Remote: \(error)")
  exit(1)
}
let identity: LinuxIdentity
do {
  identity = try LinuxIdentity.loadOrCreate(name: deviceName)
} catch {
  print("Remote: \(error)")
  exit(1)
}

let shared: UInt64?
if let title = value("--window") {
  guard let window = X11Windows.find(title) else {
    print("Remote: no window matches \"\(title)\"; --list shows them")
    exit(1)
  }
  shared = window
} else if arguments.contains("--desktop") {
  shared = nil
} else {
  shared = X11Windows.list().first.flatMap { X11Windows.window($0.id) }
}

var configuration = RemoteHost.Configuration(
  deviceName: deviceName, codecs: [.h264], bitrate: bitrate, fps: fps,
  maxDimension: maxDimension, scalesResolution: false)
// Agents connect with the token instead of pairing; host tools let their jobs launch and quit apps (a test VM).
configuration.agentToken = value("--token") ?? ProcessInfo.processInfo.environment["REMOTE_TOKEN"]
configuration.hostTools = arguments.contains("--host-tools")
/// The viewers let in before, beside the identity in ~/.local/share/v57/Remote.
let trust = FileTrustStore(url: LinuxIdentity.directory.appendingPathComponent("trusted-viewers.json"))
let host = RemoteHost(
  configuration: configuration, trust: trust, injector: X11InputInjector(),
  makeSource: { [shared] in X11CaptureSource(window: shared) },
  makeEncoder: { settings, onEncoded in try X264Encoder(settings: settings, onEncoded: onEncoded) })
if value("--window") == nil, !arguments.contains("--desktop") {
  host.windowSources = RemoteHost.WindowSources(
    list: { X11Windows.list() },
    make: { id in X11Windows.window(id).map { X11CaptureSource(window: $0) } })
}

/// Pairing requests waiting for a y on the console.
final class Pending: @unchecked Sendable {
  let lock = NSLock()
  var requests: [RemoteHost.PairingRequest] = []
}
let pending = Pending()
host.onPairingRequest = { [approvesEveryone, pending] request in
  if approvesEveryone {
    print("Remote: approved \(request.deviceName)")
    return request.approve()
  }
  pending.lock.withLock { pending.requests.append(request) }
  print("Remote: \(request.deviceName) wants to connect, code \(request.code). Let it in? [y: full control, v: view only, N]")
}
host.onStateChange = { state in
  switch state {
  case .idle: print("Remote: idle")
  case .pairing(let viewer, let code): print("Remote: pairing with \(viewer), code \(code)")
  case .streaming(let viewer, let info): print("Remote: streaming to \(viewer): \(info)")
  }
}

let listener = LinuxQUICListener(identity: identity, port: port)
do {
  try listener.start { [host] connection in host.accept(connection) }
} catch {
  print("Remote: can't listen on UDP \(port): \(error)")
  exit(1)
}
print("Remote: sharing \(shared.map { X11Windows.title(of: $0) } ?? "the screen") on UDP \(port) as \(deviceName)")
print("Remote: fingerprint \(identity.fingerprint)")
// Viewers on the local network list this host (DNS-SD through the avahi-daemon) unless --no-advertise.
let advertiser = HostAdvertiser()
if !CommandLine.arguments.contains("--no-advertise") {
  advertiser.start(name: deviceName, port: port) { event in
    switch event {
    case .registered(let name): print("Remote: advertised as \(name)")
    case .failed(let reason): print("Remote: not advertised: \(reason)")
    }
  }
}

Thread.detachNewThread { [pending] in
  while let line = readLine() {
    guard let request = pending.lock.withLock({ pending.requests.isEmpty ? nil : pending.requests.removeFirst() })
    else { continue }
    switch line.lowercased().prefix(1) {
    case "y": request.approve(.fullControl)
    case "v": request.approve(.viewOnly)
    default: request.deny()
    }
  }
}
dispatchMain()
