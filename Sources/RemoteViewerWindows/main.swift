import Foundation
import RemoteCore
import RemoteKit
import RemoteWindows
import WinSDK

/// Views and controls a Remote host (a Mac, or another PC running RemoteHostWindows) from this PC.
///
///     RemoteViewerWindows <host>[:port] [--window <id>] [--max-dimension 2560] [--fps 60] [--maximized]
///
/// The host shows a pairing code the first time: check it's the same one here and approve it there. Debug builds take
/// `--trust-new-host` for test hosts, with nobody comparing. Its windows (when it lets viewers pick) are in the Windows
/// menu.

let arguments = Array(CommandLine.arguments.dropFirst())
@MainActor func value(_ name: String) -> String? {
  guard let i = arguments.firstIndex(of: name), i + 1 < arguments.count else { return nil }
  return arguments[i + 1]
}
guard let address = arguments.first, !address.hasPrefix("--") else {
  MessageBoxW(
    nil, Array("Usage: RemoteViewerWindows <host>[:port] [--window <id>]".utf16) + [0], Array("Remote".utf16) + [0],
    UINT(MB_OK))
  exit(2)
}
let parts = address.split(separator: ":")
let hostName = String(parts[0])
let port = parts.count > 1 ? UInt16(parts[1]) ?? 47990 : 47990
let deviceName = ProcessInfo.processInfo.environment["COMPUTERNAME"] ?? "Windows PC"

func fail(_ message: String) -> Never {
  print("Remote: \(message)")
  MessageBoxW(nil, Array(message.utf16) + [0], Array("Remote".utf16) + [0], UINT(MB_OK | MB_ICONERROR))
  exit(1)
}

setvbuf(stdout, nil, _IONBF, 0)
do { try WindowsQUIC.open() } catch { fail("\(error)") }
let identity: WindowsIdentity
do { identity = try WindowsIdentity.loadOrCreate(name: deviceName) } catch { fail("\(error)") }
let connection: any Connection
do { connection = try WindowsQUIC.connect(host: hostName, port: port, identity: identity) } catch {
  fail("Can't reach \(address): \(error)")
}

/// The hosts paired with before, in %APPDATA%\v57\Remote.
let trust = FileTrustStore(
  url: URL(fileURLWithPath: ProcessInfo.processInfo.environment["APPDATA"] ?? NSTemporaryDirectory())
    .appendingPathComponent("v57").appendingPathComponent("Remote").appendingPathComponent("trusted-hosts.json"))
let viewer = RemoteViewer(
  deviceName: deviceName, connection: connection, trust: trust, hostKey: address,
  maxDimension: value("--max-dimension").flatMap { Int($0) } ?? 2560, maxFPS: value("--fps").flatMap { Int($0) } ?? 60,
  window: value("--window").flatMap { UInt32($0) } ?? 0, codecs: MediaFoundationDecoder.codecs,
  makeDecoder: { onFrame, onNeedsKeyframe in MediaFoundationDecoder(onFrame: onFrame, onNeedsKeyframe: onNeedsKeyframe) })
#if DEBUG
viewer.acceptsNewHost = arguments.contains("--trust-new-host")
#endif
viewer.reconnect = { [hostName, port, identity] in try? WindowsQUIC.connect(host: hostName, port: port, identity: identity) }

let window = ViewerWindow()
window.open(title: "Remote — \(address)", maximized: arguments.contains("--maximized"))

/// The stream's name, for the title as stats arrive.
final class Title: @unchecked Sendable {
  let lock = NSLock()
  var name = ""
}
let title = Title()
viewer.onFrame = { [window] frame in window.show(frame) }
viewer.onWindows = { [window] list in window.setWindows(list) }
viewer.onStateChange = { [window, viewer, title, address] state in
  print("Remote: \(state)")
  switch state {
  case .connecting: window.setTitle("Remote — connecting to \(address)")
  case .pairing(let code, hostVerified: false):
    window.setTitle("Remote — does \(address) show code \(code)?")
    let question = "This host is new here. Does it show the code \(code)?"
    Thread.detachNewThread {
      let answer = MessageBoxW(nil, Array(question.utf16) + [0], Array("Remote".utf16) + [0], UINT(MB_YESNO | MB_ICONQUESTION))
      if answer == IDYES { viewer.confirmHost() } else { viewer.rejectHost() }
    }
  case .pairing(let code, hostVerified: true):
    window.setTitle("Remote — approve \(deviceName) on the host: code \(code)")
  case .waitingForStream: window.setTitle("Remote — \(address)")
  case .streaming(let info):
    title.lock.withLock { title.name = info.title.isEmpty ? address : info.title }
    window.setTitle(title.lock.withLock { title.name })
    viewer.requestWindows()
  case .closed(let reason): window.setTitle("Remote — \(reason ?? "disconnected")")
  }
}
viewer.onStats = { [window, title] stats in
  let rtt = stats.roundTrip.map { String(format: "%.0f ms", $0) } ?? "–"
  window.setTitle(
    title.lock.withLock { title.name }, status: "\(stats.framesPerSecond) fps, \(stats.bitsPerSecond / 1000) kbps, \(rtt)")
}
window.onInput = { [viewer] event in viewer.send(event) }
window.onSelectWindow = { [viewer] id in viewer.selectWindow(id) }
window.onClose = { [viewer] in viewer.close() }
viewer.start()
window.runMessageLoop()
