#if os(macOS)
import Foundation

/// `remote-cli serve <host:port>`: an MCP server on stdin and stdout (JSON-RPC, one message per line) for agents.
/// It keeps one session to the host across tool calls, connects again when the host restarted (a rebuilt app), and
/// returns the pictures jobs make inline, so the agent sees them without reading files.
final class Server: @unchecked Sendable {
  private let make: () -> Session
  private var session: Session?
  private let output = NSLock()
  /// Pictures returned inline per call; more are listed by path.
  static let maxImages = 6

  init(make: @escaping () -> Session) {
    self.make = make
  }

  func run() -> Never {
    while let line = readLine(strippingNewline: true) {
      guard !line.trimmingCharacters(in: .whitespaces).isEmpty,
        let message = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
      else {
        reply(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "parse error"]])
        continue
      }
      handle(message)
    }
    session?.close()
    Thread.sleep(forTimeInterval: 0.2)
    exit(0)
  }

  private func reply(_ object: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return }
    output.withLock {
      FileHandle.standardOutput.write(data)
      FileHandle.standardOutput.write(Data("\n".utf8))
    }
  }

  private func handle(_ message: [String: Any]) {
    let method = message["method"] as? String ?? ""
    guard let id = message["id"] else { return }  // a notification (notifications/initialized, cancelled)
    let params = message["params"] as? [String: Any] ?? [:]
    func result(_ r: [String: Any]) { reply(["jsonrpc": "2.0", "id": id, "result": r]) }
    switch method {
    case "initialize":
      result([
        "protocolVersion": params["protocolVersion"] as? String ?? "2025-06-18",
        "capabilities": ["tools": [String: Any]()],
        "serverInfo": ["name": "remote-cli", "version": "1"],
        "instructions": Self.instructions,
      ])
    case "ping":
      result([:])
    case "tools/list":
      result(["tools": [Self.tool]])
    case "tools/call":
      let name = params["name"] as? String
      let arguments = params["arguments"] as? [String: Any] ?? [:]
      guard name == "remote" else {
        reply(["jsonrpc": "2.0", "id": id, "error": ["code": -32602, "message": "unknown tool \(name ?? "")"]])
        return
      }
      var commands: [String] = []
      if let list = arguments["commands"] as? [String] { commands = list }
      if let one = arguments["command"] as? String { commands.append(one) }
      result(call(commands))
    default:
      reply(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "unknown method \(method)"]])
    }
  }

  static let instructions = """
    Remote shows and drives an app on a Remote host (a Mac, or a Windows or Linux VM) for testing apps. Call the \
    remote tool with commands, one per line as remote-cli takes them: shot for exact stills, capture … then click \
    "Button" for animations as one frame sheet (audio adds the sound's timeline), elements for what's on screen, \
    compare and measure for UI adjustments. The session stays open between calls. A Mac host puts input into its \
    window in the background, which never drives hover: to check hover, tooltips or drags, run input mouse first \
    (the window comes forward and the Mac's own pointer moves, so whoever is at the Mac sees it), then input \
    background to hand the Mac back.
    """

  static var tool: [String: Any] {
    [
      "name": "remote",
      "description": "Runs remote-cli commands in order on the connected host and returns their lines, with the pictures they make inline. Stops at the first failing command.\n\n" + usage,
      "inputSchema": [
        "type": "object",
        "properties": [
          "commands": [
            "type": "array", "items": ["type": "string"],
            "description": "Commands, each like a remote-cli argument: \"click \\\"Save\\\"\", \"shot region br 300x80\", \"capture fps 30 for 600ms then click \\\"Animate\\\"\".",
          ]
        ],
        "required": ["commands"],
      ] as [String: Any],
    ]
  }

  /// Runs the commands, connecting first when needed; the lines and up to `maxImages` pictures come back.
  private func call(_ commands: [String]) -> [String: Any] {
    final class Lines: @unchecked Sendable {
      let lock = NSLock()
      var all: [String] = []
      func add(_ s: String) { lock.withLock { all.append(s) } }
    }
    let lines = Lines()
    var failed = false
    // Every command is checked before anything runs, as the CLI does.
    var parsed: [(String, Command)] = []
    for text in commands {
      do throws(Failure) {
        parsed.append((text, try Command(parsing: text)))
      } catch {
        return ["content": [["type": "text", "text": "error: \(text): \(error.message)"]], "isError": true]
      }
    }
    do throws(Failure) {
      // A link that died since the last call (the host restarted) shows only when used: start over once.
      for attempt in 0..<2 {
        let session = try connected(log: lines.add)
        session.emit = { lines.add($0) }
        defer { session.emit = { say($0) } }
        var retry = false
        for (n, (text, command)) in parsed.enumerated() {
          do throws(Failure) {
            try session.run(command)
          } catch {
            if n == 0, attempt == 0, !session.isStreaming {
              retry = true
            } else {
              lines.add("error: \(text): \(error.message)")
              failed = true
            }
            break
          }
        }
        if !retry { break }
        lines.add("the host restarted; connecting again")
      }
    } catch {
      lines.add("error: \(error.message)")
      failed = true
    }
    let all = lines.lock.withLock { lines.all }
    var content: [[String: Any]] = [["type": "text", "text": all.joined(separator: "\n")]]
    var images = 0
    for line in all where line.hasPrefix("file ") && line.hasSuffix(".png") {
      guard images < Self.maxImages, let data = FileManager.default.contents(atPath: String(line.dropFirst(5))) else { continue }
      content.append(["type": "image", "data": data.base64EncodedString(), "mimeType": "image/png"])
      images += 1
    }
    return ["content": content, "isError": failed]
  }

  /// The open session, or a new one when there's none or the host ended the last one.
  private func connected(log: (String) -> Void) throws(Failure) -> Session {
    if let session, session.isStreaming { return session }
    session?.close()
    let fresh = make()
    session = fresh
    do throws(Failure) {
      try fresh.connect()
    } catch {
      session = nil
      fresh.close()
      throw Failure("connect failed: \(error.message)")
    }
    if let info = fresh.streamInfo {
      log("connected: \(info.width)x\(info.height) source=\(info.sourceWidth)x\(info.sourceHeight) title=\(quoted(info.title))")
    }
    return fresh
  }
}
#endif
