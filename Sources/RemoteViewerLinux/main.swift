import CRemoteLinux
import Foundation
import RemoteCore
import RemoteKit
import RemoteLinux

/// Views and controls a Remote host (a Mac, a PC or another Linux desktop) from this Linux desktop (X11).
///
///     RemoteViewerLinux <host>[:port] [--window <id>] [--max-dimension 2560] [--fps 60]
///
/// The host shows a pairing code the first time: check it's the same one here (y and Enter in this console) and approve
/// it there. Debug builds take `--trust-new-host` for test hosts, with nobody comparing. Ctrl+Alt+Page Down/Up switch
/// between the host's windows when it lets viewers pick them (they're listed on stdout).

let arguments = Array(CommandLine.arguments.dropFirst())
@MainActor func value(_ name: String) -> String? {
  guard let i = arguments.firstIndex(of: name), i + 1 < arguments.count else { return nil }
  return arguments[i + 1]
}
guard let address = arguments.first, !address.hasPrefix("--") else {
  print("Usage: RemoteViewerLinux <host>[:port] [--window <id>] [--max-dimension 2560] [--fps 60]")
  exit(2)
}
let parts = address.split(separator: ":")
let hostName = String(parts[0])
let port = parts.count > 1 ? UInt16(parts[1]) ?? 47990 : 47990
let deviceName = ProcessInfo.processInfo.hostName

func fail(_ message: String) -> Never {
  print("Remote: \(message)")
  exit(1)
}

rl_line_buffer_stdout()
do { try LinuxQUIC.open() } catch { fail("\(error)") }
let identity: LinuxIdentity
do { identity = try LinuxIdentity.loadOrCreate(name: deviceName) } catch { fail("\(error)") }
let connection: any Connection
do { connection = try LinuxQUIC.connect(host: hostName, port: port, identity: identity) } catch {
  fail("Can't reach \(address): \(error)")
}

/// The hosts paired with before, beside the identity in ~/.local/share/v57/Remote.
let trust = FileTrustStore(url: LinuxIdentity.directory.appendingPathComponent("trusted-hosts.json"))
let viewer = RemoteViewer(
  deviceName: deviceName, connection: connection, trust: trust, hostKey: address,
  maxDimension: value("--max-dimension").flatMap { Int($0) } ?? 2560, maxFPS: value("--fps").flatMap { Int($0) } ?? 60,
  window: value("--window").flatMap { UInt32($0) } ?? 0, codecs: FFmpegDecoder.codecs,
  makeDecoder: { onFrame, onNeedsKeyframe in FFmpegDecoder(onFrame: onFrame, onNeedsKeyframe: onNeedsKeyframe) })
#if DEBUG
viewer.acceptsNewHost = arguments.contains("--trust-new-host")
#endif
viewer.reconnect = { [hostName, port, identity] in try? LinuxQUIC.connect(host: hostName, port: port, identity: identity) }

let window = LinuxViewerWindow()
do { try window.open(title: "Remote — \(address)") } catch { fail("\(error)") }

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
    window.setTitle("Remote — does \(address) show code \(code)? y and Enter in the console")
    print("Remote: this host is new here. Does it show code \(code)? [y/N]")
    Thread.detachNewThread {
      if readLine()?.lowercased().hasPrefix("y") == true { viewer.confirmHost() } else { viewer.rejectHost() }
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
window.run()
