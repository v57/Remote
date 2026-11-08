// remote-cli: a scriptable viewer for testing apps on a Remote host without a screen (an agent driving a Mac, or
// Windows apps in a VM). It connects, runs its commands one after another, prints one line per step and exits
// non-zero at the first thing that fails.
//
//   remote-cli <host:port> [options] [command ...]      each argument is one command
//   remote-cli <host:port> [options] --script <file>    one command per line, `#` comments, `-` reads stdin
//   remote-cli --browse [seconds]                       lists the hosts on the local network (Bonjour)
//   remote-cli serve <host:port> [options]              an MCP server on stdio for agents (Serve.swift)
//   remote-cli --ios <udid|name> [command ...]          an iPhone or iPad through the device agent (Device.swift)
//
// `remote-cli --help` lists the commands.
#if os(macOS)
import Foundation
import Network
import RemoteCore
import RemoteInspect
import RemoteKit
import RemoteTransport
import Security

// MARK: - Main

/// This executable's code directory hash, which the keychain ties the identity's key to.
func buildID() -> String {
  var code: SecCode?
  var staticCode: SecStaticCode?
  var info: CFDictionary?
  guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
    SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
    SecCodeCopySigningInformation(staticCode, [], &info) == errSecSuccess,
    let hash = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data
  else {
    // Unsigned: the file's modification date stands in.
    let path = Bundle.main.executablePath ?? CommandLine.arguments[0]
    let date = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    return "mtime:\(date?.timeIntervalSince1970 ?? 0)"
  }
  return "cdhash:" + hash.map { String(format: "%02x", $0) }.joined()
}

setvbuf(stdout, nil, _IOLBF, 0)
if CommandLine.arguments.dropFirst().first == "--ios" { runDevice(Array(CommandLine.arguments.dropFirst(2))) }
if CommandLine.arguments.dropFirst().first == "--browse" {
  // The app's HostBrowser: print each host as it appears, then the list once the time is up.
  let seconds = CommandLine.arguments.dropFirst(2).first.flatMap(Double.init) ?? 5
  let browser = HostBrowser()
  final class Seen: @unchecked Sendable {
    let lock = NSLock()
    var names: [String] = []
  }
  let seen = Seen()
  browser.start { hosts in
    for host in hosts {
      let isNew = seen.lock.withLock { () -> Bool in
        guard !seen.names.contains(host.name) else { return false }
        seen.names.append(host.name)
        return true
      }
      if isNew { say("found \(host.name) (\(host.endpoint))") }
    }
  }
  Thread.sleep(forTimeInterval: seconds)
  browser.stop()
  let names = seen.lock.withLock { seen.names }
  say(names.isEmpty ? "no hosts" : "hosts: " + names.joined(separator: ", "))
  exit(0)
}
let serving = CommandLine.arguments.dropFirst().first == "serve"
if serving { sayToStandardError = true }
let options: Options
do throws(Failure) {
  options = try parseOptions(Array(CommandLine.arguments.dropFirst(serving ? 2 : 1)))
  if serving, !options.commands.isEmpty { throw Failure("serve takes no commands; they come as tool calls", code: 2) }
} catch {
  complain(error.message)
  exit(error.code)
}

// The keychain identity belongs to the build that made it: the login keychain asks for its password before another
// build (a new ad-hoc signature) may sign with its key, which would block a headless run until it times out. So a new
// build replaces the identity, which needs no prompt, and the host asks to approve this device again.
let identityLabel = options.identity == "default" ? "dev.v57.remote.cli" : "dev.v57.remote.cli.\(options.identity)"
let identity: DeviceIdentity
do {
  let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("dev.v57.remote.cli")
  let marker = directory.appendingPathComponent("\(options.identity).build")
  let build = buildID()
  let madeBy = try? String(contentsOf: marker, encoding: .utf8)
  if madeBy != build {
    DeviceIdentity.delete(label: identityLabel)
    if madeBy != nil { say("new build: a new identity for this device (approve it on the host)") }
  }
  identity = try DeviceIdentity.loadOrCreate(label: identityLabel, name: options.name)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  try build.write(to: marker, atomically: true, encoding: .utf8)
} catch {
  complain("no device identity in the keychain: \(error)")
  exit(1)
}

/// The hosts this tool verified, each pinned to the address it was reached at. Plain JSON: a process of this user can
/// edit it, and can replace this binary as well, so a signature here would protect nothing.
let knownHosts = FileTrustStore(
  url: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("dev.v57.remote.cli").appendingPathComponent("known-hosts.json"))

func makeSession() -> Session {
  let viewer = RemoteViewer(
    deviceName: options.name, connection: QUICTransport.connect(to: options.endpoint, identity: identity),
    trust: knownHosts, hostKey: options.display, window: options.window)
  viewer.acceptsNewHost = options.trustNewHost
  // A link that fails mid-run (a VM's network hiccup) is reached again the same way; the stream carries on. `serve`
  // starts a new session instead: there the host restarting (a rebuilt app) is the usual reason.
  let endpoint = options.endpoint
  if !serving { viewer.reconnect = { QUICTransport.connect(to: endpoint, identity: identity) } }
  viewer.token = options.token
  return Session(viewer: viewer, timeout: options.timeout, outDirectory: options.outDirectory, asks: !serving && isatty(0) != 0)
}

if serving {
  let server = Server(make: makeSession)
  Thread.detachNewThread { server.run() }
  dispatchMain()
}
let session = makeSession()

/// The run's shots, each with the input before it, for `--sheet`.
let sheetLock = NSLock()
nonisolated(unsafe) var sheetShots: [(file: URL, action: String)] = []

/// `--sheet`: the run's shots on one picture (pages when they don't fit), so an agent reads one image per run.
func writeSheet() {
  let shots = sheetLock.withLock { sheetShots }
  guard options.sheet, !shots.isEmpty else { return }
  let cells = shots.enumerated().compactMap { n, shot -> Sheet.Cell? in
    guard let data = try? Data(contentsOf: shot.file), let picture = PNG.decode(data) else { return nil }
    let label = "\(n + 1). \(shot.action)"
    return Sheet.Cell(picture: picture, label: label.count > 70 ? String(label.prefix(69)) + "…" : label)
  }
  let pages = Sheet.pages(cells, title: nil).pages
  for (n, page) in pages.enumerated() {
    let url = options.outDirectory.appendingPathComponent(n == 0 ? "sheet.png" : "sheet-\(n + 1).png")
    do {
      try PNG.encode(page).write(to: url)
      say("file \(url.path)")
    } catch {
      complain("could not write \(url.path): \(error.localizedDescription)")
    }
  }
}

let finishing = NSLock()
nonisolated(unsafe) var finished = false

/// Prints `error`, says goodbye to the host (it serves one viewer at a time) and exits once the goodbye had time to
/// leave. Only the first call does: an interrupt can arrive while a command fails.
@Sendable func finish(_ code: Int32, _ error: String? = nil) -> Never {
  if !finishing.withLock({ () -> Bool in defer { finished = true }; return !finished }) {
    while true { Thread.sleep(forTimeInterval: 60) }
  }
  if let error { complain(error) }
  writeSheet()
  session.close()
  Thread.sleep(forTimeInterval: 0.2)
  exit(code)
}

signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
var signalSources: [DispatchSourceSignal] = []
for sig in [SIGINT, SIGTERM] {
  let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
  source.setEventHandler { @Sendable in finish(130, "interrupted") }
  source.resume()
  signalSources.append(source)
}

let commands = options.commands
let display = options.display
Thread.detachNewThread {
  do throws(Failure) {
    say("connecting to \(display)")
    try session.connect()
    if let info = session.streamInfo {
      say(
        "ok connected \(info.codec) \(info.width == 0 ? "paused" : "\(info.width)x\(info.height)") source=\(info.sourceWidth)x\(info.sourceHeight) window=\(info.window) title=\(quoted(info.title))"
      )
    }
  } catch {
    finish(error.code, "connect failed: \(error.message)")
  }
  var action = "at the start"
  for (text, command) in commands {
    let before = session.lastResult
    do throws(Failure) {
      try session.run(command)
    } catch {
      finish(error.code, "\(text): \(error.message)")
    }
    if text.hasPrefix("shot"), let file = session.lastResult, file != before {
      sheetLock.withLock { sheetShots.append((file, action)) }
    } else if !text.hasPrefix("wait") {
      action = "after " + text
    }
  }
  finish(0)
}

dispatchMain()
#else
print("remote-cli runs on macOS")
#endif
