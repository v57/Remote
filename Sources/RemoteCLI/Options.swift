#if os(macOS)
import Foundation
import Network
import RemoteTransport

let usage = """
  usage: remote-cli <host:port> [options] [command ...]
         remote-cli <host:port> [options] --script <file|->
         remote-cli --ios <udid|name> [command ...]   an iPhone or iPad through the device agent (--ios x --help)
         remote-cli --browse [seconds]   the hosts on the local network, as the app lists them (default 5 s)
         remote-cli serve <host:port> [options]   an MCP server on stdio: one tool, remote, runs these commands
                                         in a session that stays open (and reconnects), pictures returned inline

  <host:port> can be bonjour:<name>, a host --browse found, connected to by its Bonjour service as the app does.

  options:
    --script <file>     commands from a file (one per line, # comments; - reads stdin), after any given as arguments
    --window <id>       ask the host for this window at connect (a host that lets viewers pick windows)
    --name <name>       the device name the host shows (default: "remote-cli on <this Mac>")
    --timeout <s>       how long to wait to connect, for the pairing approval and for each wait (default 30)
    --identity <name>   which of this Mac's remote-cli identities to use (default: default). A host approves an
                        identity once; each new build of remote-cli makes a new one (no keychain prompt)
    --token <token>     the host's agent token (its -RemoteAgentToken; also $REMOTE_TOKEN): in without pairing, and
                        the host proves it has it too, so no code to compare
    --trust-new-host    take a host this tool hasn't seen as verified, with nobody comparing its code: only for a test
                        host you started yourself. It is pinned to this address after that; a changed key stops the run
    --out <dir>         where job results go (default: a new folder in $TMPDIR/remote-cli)
    --sheet             also join the run's shots into one picture, sheet.png (more pages when needed), each
                        labelled with the input before it: one image to read instead of one per step

  The video starts paused (the host captures nothing for it; jobs take their own pictures) and resumes for the
  first command that needs it: waitframe, screenshot, pixel coordinates (640px), zoom, settings, select.

  commands (x y: 0...1 of the stream's whole source, or pixels of the latest frame written like 640px):
    wait <seconds>                     sleep
    waitframe                          until a new decoded frame arrives
    screenshot <file.png>              the latest decoded frame as a PNG
    move x y [modifier ...]            pointer move
    click x y [modifier ...] | rightclick x y [modifier ...] | doubleclick x y [modifier ...]
                                       modifiers (cmd shift option control, or option+shift) are held down
                                       around the input: click 0.2 0.3 option is an option-click
    drag x1 y1 x2 y2 [modifier ...]    left button down, moves over ~200 ms, up
    scroll dy [dx]                     a trackpad scroll in points (positive dy moves the content down)
    key <name|0xHID> [modifier ...]    names: return tab escape space backspace delete up down left right home end
                                       pageup pagedown a-z 0-9 f1-f12; modifiers: cmd shift option control
    type <text>                        committed text (verbatim; wrap in "..." for edge spaces or \\n \\t \\" \\\\)
    windows                            the windows the host lets this viewer pick: id, size, app, title
    select <window id | app or title>  show another window in this stream
    info                               the stream: codec, size, fps, bitrate, source size, window, title
    settings <dimension> <bitrate> <fps> <codec>   0/auto for automatic; codec h264, hevc, av1 or auto
    zoom x y w h | zoom full           stream only this part of the source, at full detail
    input background | mouse           how a Mac host puts this session's input into a shared window: background
                                       (the app alone; no hover) or mouse (the window comes forward and the Mac's
                                       own pointer moves: hover and tooltips work, and whoever is at the Mac sees it)

  jobs, run on the host on its own clock (results are files, printed as `file <path>`; end a job with `> f.png` to
  name the first one). Points: 0...1 (a fraction), 120 or 120pt, 25%, 240px (the source's pixels), right-20
  bottom-20 center+40 (from an edge), "Label" or @3 (an element's centre). Areas: full, auto, x y w h, br 200x80 [inset 8], "Label"
  [pad 8]. Times: +250ms, mark:name+100ms. Durations: 500ms, 2s.
    shot [region <area>] [at <time>] [scale f] [max px] [grid] [elements]
                                       an exact still, cropped; at scale 0.25 of the content's pixels unless
                                       scale or max says otherwise (scale 1: full detail); grid labels points
    capture [fps n] [for <dur> | until idle] [max <dur>] [region <area>|auto] [follow] [scale f] [changes]
            [audio] [wav] [frames] [then <input>]
                                       frames from the moment the input lands, on one contact sheet (more sheets
                                       when needed), with the motion's timing and curve; audio adds a timeline of
                                       the sound under the frames with matched onsets
    elements                           the content's accessibility elements: @n role "label" x,y wxh pt
    click|rightclick|doubleclick|move <point> [modifier ...], drag <point> <point> [modifier ...],
    scroll dy [dx] [at <point>]        input at points the host resolves (anchored, element), with
                                       modifiers held: click "Sources" option
    mark <name>                        a time to refer to later (at mark:name+100ms)
    waitidle [<quiet>] [max <dur>]     until the picture stops changing for <quiet> (default 300ms)
    waitfor [gone] "Label" [max <dur>] until an element appears (or goes)
    waitwindow <app> [max <dur>]       until the app shows a window
    resize <w>x<h>                     resize the shared window (points)
    launch <app> [args ...] | quit <app> | logs [app] | clipboard [set <text>]
                                       host tools, when the host allows them (-RemoteHostTools YES)

  on this side, over what jobs returned (a picture is a PNG path, last, now, or baseline:<name>; a capture is its
  sheet or capture.json; end with > f.png to name the image):
    compare <a> <b> [tolerance 0.05] [ignore x y w h] [view pairs|diff|onion|split]
                                       what changed, region by region (moved, resized, colour, new content), named
                                       by the elements under it when the shots kept them (shot … elements); two
                                       captures: timing, motion curves on one chart, sounds
    measure [now|<png>] [only <label> ...]
                                       padding, spacing, alignment and colours from a shot's elements and pixels
    baseline save <name> [shot options] | baseline check <name> [compare options] | baseline list
                                       screenshot tests in .remote/baselines ($REMOTE_BASELINES); check fails on a change
    variants sizes <WxH> <WxH> ... [shot options]
    variants appearance <app> | variants locale <app> <lang> <lang> ... [shot options]
                                       the same screen under each setting on one sheet, differences boxed (the app
                                       is relaunched with host tools; the host must let viewers pick windows)

  output: one line per step ("ok click 0.500 0.500"), errors on stderr.
  exit status: 0 done, 1 connection lost / timeout / failed step, 2 bad usage or command, 3 pairing denied.
  """

// MARK: - Arguments

struct Options {
  var endpoint: NWEndpoint
  var display: String
  var window: UInt32 = 0
  var name = "remote-cli on \(Host.current().localizedName ?? "Mac")"
  var timeout = 30.0
  var identity = "default"
  /// The host's agent token (`-RemoteAgentToken`), which lets this build in without pairing.
  var token = ProcessInfo.processInfo.environment["REMOTE_TOKEN"] ?? ""
  var trustNewHost = false
  var outDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("remote-cli")
    .appendingPathComponent("\(ProcessInfo.processInfo.processIdentifier)")
  var commands: [(text: String, command: Command)] = []
  /// Join the run's shots into `sheet.png` at the end (`--sheet`).
  var sheet = false
}

/// `host:port`, `[v6]:port` or a bare IPv6 address with a port after its last colon.
func parseEndpoint(_ s: String) throws(Failure) -> NWEndpoint {
  if s.hasPrefix("bonjour:") {
    let name = String(s.dropFirst("bonjour:".count))
    guard !name.isEmpty else { throw Failure("expected bonjour:<name>, got \(s)", code: 2) }
    return .service(name: name, type: QUICTransport.bonjourType, domain: "local", interface: nil)
  }
  var host: Substring
  var port: Substring
  if s.hasPrefix("["), let close = s.firstIndex(of: "]") {
    host = s[s.index(after: s.startIndex)..<close]
    let rest = s[s.index(after: close)...]
    guard rest.hasPrefix(":") else { throw Failure("expected host:port, got \(s)", code: 2) }
    port = rest.dropFirst()
  } else {
    guard let colon = s.lastIndex(of: ":") else { throw Failure("expected host:port, got \(s)", code: 2) }
    host = s[..<colon]
    port = s[s.index(after: colon)...]
  }
  guard !host.isEmpty, let number = UInt16(port), number > 0, let nwPort = NWEndpoint.Port(rawValue: number) else {
    throw Failure("expected host:port, got \(s)", code: 2)
  }
  return .hostPort(host: NWEndpoint.Host(String(host)), port: nwPort)
}

func parseOptions(_ arguments: [String]) throws(Failure) -> Options {
  var rest = arguments[...]
  var target: String?
  var lines: [String] = []
  var scripts: [String] = []
  var window: UInt32 = 0
  var name: String?
  var timeout = 30.0
  var identity = "default"
  var token: String?
  var trustNewHost = false
  var out: String?
  var sheet = false
  func value(_ flag: String) throws(Failure) -> String {
    guard let v = rest.popFirst() else { throw Failure("\(flag) needs a value", code: 2) }
    return v
  }
  while let arg = rest.popFirst() {
    switch arg {
    case "-h", "--help", "help":
      say(usage)
      exit(0)
    case "--script": scripts.append(try value(arg))
    case "--window":
      let v = try value(arg)
      guard let id = UInt32(v), id > 0 else { throw Failure("bad window id \(v)", code: 2) }
      window = id
    case "--name": name = try value(arg)
    case "--identity":
      let v = try value(arg)
      guard !v.isEmpty, v.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else {
        throw Failure("bad identity name \(v) (letters, digits, - and _)", code: 2)
      }
      identity = v
    case "--token": token = try value(arg)
    case "--trust-new-host": trustNewHost = true
    case "--out": out = try value(arg)
    case "--sheet": sheet = true
    case "--timeout":
      let v = try value(arg)
      guard let t = Double(v), t > 0, t.isFinite else { throw Failure("bad timeout \(v)", code: 2) }
      timeout = t
    case "--":
      lines.append(contentsOf: rest)
      rest = []
    default:
      if arg.hasPrefix("--") { throw Failure("unknown option \(arg)", code: 2) }
      if target == nil { target = arg } else { lines.append(arg) }
    }
  }
  guard let target else { throw Failure("missing <host:port>\n\(usage)", code: 2) }
  var options = Options(endpoint: try parseEndpoint(target), display: target)
  options.window = window
  options.timeout = timeout
  options.identity = identity
  options.sheet = sheet
  if let token { options.token = token }
  options.trustNewHost = trustNewHost
  if let out { options.outDirectory = URL(fileURLWithPath: (out as NSString).expandingTildeInPath) }
  if let name { options.name = name }

  var numbered: [(String, String)] = lines.enumerated().map { ("argument \($0.offset + 1)", $0.element) }
  for script in scripts {
    let text: String
    if script == "-" {
      text = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
    } else {
      guard let t = try? String(contentsOfFile: (script as NSString).expandingTildeInPath, encoding: .utf8) else {
        throw Failure("can't read script \(script)", code: 2)
      }
      text = t
    }
    for (i, line) in text.components(separatedBy: .newlines).enumerated() {
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
      numbered.append(("\(script):\(i + 1)", trimmed))
    }
  }
  // Every command is checked before connecting, so a typo fails at once instead of halfway through a run.
  for (place, line) in numbered {
    do throws(Failure) {
      options.commands.append((line.trimmingCharacters(in: .whitespaces), try Command(parsing: line)))
    } catch {
      throw Failure("\(place): \(error.message): \(line)", code: 2)
    }
  }
  return options
}
#endif
