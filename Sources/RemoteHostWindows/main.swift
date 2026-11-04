import Foundation
import RemoteCore
import RemoteKit
import RemoteWindows
import WinSDK

/// Shares this PC with Remote viewers on the Mac, iPhone and iPad.
///
///     RemoteHostWindows [--port 47990] [--window <title or app> | --windows | --desktop] [--approve-all]
///                       [--fps 30] [--bitrate 8000000] [--max-dimension 1920] [--list]
///                       [--token <secret>] [--host-tools]
///
/// `--windows` (the default) lets viewers pick windows, each its own stream; `--window` shares one; `--desktop` the
/// whole screen. A viewer that isn't paired yet shows a code: type y and Enter here to let it in, or pass
/// `--approve-all` (a test VM). `--token` (or REMOTE_TOKEN) lets agents in that send it; `--host-tools` lets their
/// jobs launch and quit apps and read their output. Must run in the signed-in desktop session (GDI capture and
/// SendInput need it).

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

SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2)
setvbuf(stdout, nil, _IONBF, 0)  // the CRT has no line buffering

if arguments.contains("--list") {
  for window in WindowsWindows.list() { print("\(window.id)\t\(window.app)\t\(window.title)\t\(window.width)×\(window.height)") }
  exit(0)
}

let deviceName = ProcessInfo.processInfo.environment["COMPUTERNAME"] ?? ProcessInfo.processInfo.hostName
do {
  try WindowsQUIC.open()
} catch {
  print("Remote: \(error)")
  exit(1)
}
let identity: WindowsIdentity
do {
  identity = try WindowsIdentity.loadOrCreate(name: deviceName)
} catch {
  print("Remote: \(error)")
  exit(1)
}

let shared: HWND?
if let title = value("--window") {
  guard let window = WindowsWindows.find(title) else {
    print("Remote: no window matches \"\(title)\"; --list shows them")
    exit(1)
  }
  shared = window
} else if arguments.contains("--desktop") {
  shared = nil
} else {
  shared = WindowsWindows.list().first.flatMap { WindowsWindows.window($0.id) }
}

var configuration = RemoteHost.Configuration(
  deviceName: deviceName, codecs: [.h264], bitrate: bitrate, fps: fps,
  maxDimension: maxDimension, scalesResolution: false)
// Agents connect with the token instead of pairing; host tools let their jobs launch and quit apps (a test VM).
configuration.agentToken = value("--token") ?? ProcessInfo.processInfo.environment["REMOTE_TOKEN"]
configuration.hostTools = arguments.contains("--host-tools")
/// The viewers let in before, in %APPDATA%\v57\Remote.
let trust = FileTrustStore(
  url: URL(fileURLWithPath: ProcessInfo.processInfo.environment["APPDATA"] ?? NSTemporaryDirectory())
    .appendingPathComponent("v57").appendingPathComponent("Remote").appendingPathComponent("trusted-viewers.json"))
let host = RemoteHost(
  configuration: configuration, trust: trust, injector: WindowsInputInjector(),
  makeSource: { [shared = shared.map { UInt(bitPattern: $0) }] in GDICaptureSource(window: shared.flatMap { HWND(bitPattern: $0) }) },
  makeEncoder: { settings, onEncoded in try MediaFoundationEncoder(settings: settings, onEncoded: onEncoded) })
if value("--window") == nil, !arguments.contains("--desktop") {
  host.windowSources = RemoteHost.WindowSources(
    list: { WindowsWindows.list() },
    make: { id in WindowsWindows.window(id).map { GDICaptureSource(window: $0) } })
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

let listener = WindowsQUICListener(identity: identity, port: port)
do {
  try listener.start { [host] connection in host.accept(connection) }
} catch {
  print("Remote: can't listen on UDP \(port): \(error)")
  exit(1)
}
print("Remote: sharing \(shared.map { WindowsWindows.title(of: $0) } ?? "the screen") on UDP \(port) as \(deviceName)")
print("Remote: fingerprint \(identity.fingerprint)")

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
