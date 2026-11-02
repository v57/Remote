import Foundation
import RemoteCore
import RemoteInspect

/// The jobs that reach past the shared content into the host: starting and quitting the app under test, its output,
/// the clipboard. Only when the host was started with them allowed (`RemoteHost.Configuration.hostTools`).
enum HostTools {
  #if os(iOS)
  /// iOS can't start other programs (no `Process`), and its app only views.
  static func run(_ job: Job) async throws -> String { throw JobRunner.Failed("no host tools on iOS") }
  #else
  /// Output of apps started with `launch`, by the name they were launched under.
  nonisolated(unsafe) static var logs: [String: (url: URL, read: Int)] = [:]
  static let lock = NSLock()

  static func run(_ job: Job) async throws -> String {
    switch job {
    case .launch(let app, let arguments): return try launch(app, arguments)
    case .quit(let app): return try quit(app)
    case .logs(let app): return try readLogs(app)
    case .clipboard(let text): return try clipboard(text)
    default: throw JobRunner.Failed("not a host tool")
    }
  }

  static func directory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dev.v57.remote.logs")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  /// The name an app is known by: `Remote Test` for `/path/Remote Test.app`, `Target` for `C:\dev\Target.exe`.
  static func name(_ app: String) -> String {
    let last = app.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? app
    for suffix in [".app", ".exe", ".EXE"] where last.hasSuffix(suffix) { return String(last.dropLast(4)) }
    return last
  }

  static func launch(_ app: String, _ arguments: [String]) throws -> String {
    let key = name(app)
    let log = try directory().appendingPathComponent("\(key.replacingOccurrences(of: "/", with: "_")).log")
    FileManager.default.createFile(atPath: log.path, contents: nil)
    let process = Process()
    #if os(macOS)
    // In the background, a new instance, its output to the log (Launch Services, as `open -g` does).
    process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    var args = ["-g", "-n", "--stdout", log.path, "--stderr", log.path]
    let path = (app as NSString).expandingTildeInPath
    if FileManager.default.fileExists(atPath: path) { args.append(path) } else { args += ["-a", app] }
    if !arguments.isEmpty { args += ["--args"] + arguments }
    process.arguments = args
    #else
    guard let executable = executable(app) else { throw JobRunner.Failed("no program \(app) here or in PATH") }
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    // Apps on v57's SwiftUI open their element channel, so `elements` and element points work for them.
    process.environment = ProcessInfo.processInfo.environment.merging(SwiftUIElements.environment) { _, new in new }
    let handle = try FileHandle(forWritingTo: log)
    process.standardOutput = handle
    process.standardError = handle
    #endif
    let errors = Pipe()
    #if os(macOS)
    process.standardError = errors
    #endif
    try process.run()
    #if os(macOS)
    process.waitUntilExit()
    if process.terminationStatus != 0 {
      let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      throw JobRunner.Failed("couldn't launch \(app): \(message.isEmpty ? "open exited \(process.terminationStatus)" : message)")
    }
    #endif
    lock.withLock { logs[key.lowercased()] = (log, 0) }
    return "ok launch \(key)\(arguments.isEmpty ? "" : " " + arguments.joined(separator: " ")) (its output: logs \(key.contains(" ") ? "\"\(key)\"" : key))"
  }

  /// A path as given, or a bare name looked up in PATH (with ".exe" on Windows), as a shell would.
  static func executable(_ app: String) -> String? {
    let path = (app as NSString).expandingTildeInPath
    let files = FileManager.default
    #if os(Windows)
    let names = path.lowercased().hasSuffix(".exe") ? [path] : [path, path + ".exe"]
    let separator: Character = ";"
    let isBare = !path.contains("\\") && !path.contains("/")
    #else
    let names = [path]
    let separator: Character = ":"
    let isBare = !path.contains("/")
    #endif
    if !isBare { return names.first { files.fileExists(atPath: $0) } }
    let directories = (ProcessInfo.processInfo.environment["PATH"] ?? ProcessInfo.processInfo.environment["Path"] ?? "")
      .split(separator: separator).map(String.init)
    for directory in directories {
      for name in names {
        let candidate = URL(fileURLWithPath: directory).appendingPathComponent(name).path
        if files.isExecutableFile(atPath: candidate) { return candidate }
      }
    }
    return nil
  }

  static func quit(_ app: String) throws -> String {
    let process = Process()
    #if os(Windows)
    process.executableURL = URL(fileURLWithPath: "C:\\Windows\\System32\\taskkill.exe")
    process.arguments = ["/IM", name(app).hasSuffix(".exe") ? name(app) : name(app) + ".exe"]
    #else
    process.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
    process.arguments = ["-x", name(app)]
    #endif
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw JobRunner.Failed("no running app \(name(app))") }
    return "ok quit \(name(app))"
  }

  /// What the app wrote since the last read.
  static func readLogs(_ app: String?) throws -> String {
    let entry = lock.withLock { () -> (String, URL, Int)? in
      if let app, let e = logs[name(app).lowercased()] { return (name(app).lowercased(), e.url, e.read) }
      if app == nil, logs.count == 1, let (k, e) = logs.first { return (k, e.url, e.read) }
      return nil
    }
    guard let (key, url, read) = entry else {
      throw JobRunner.Failed(app == nil ? "say which app (launched: \(lock.withLock { logs.keys.sorted() }.joined(separator: ", ")))" : "\(app!) wasn't started with launch")
    }
    let data = (try? Data(contentsOf: url)) ?? Data()
    let new = data.count > read ? data.subdata(in: read..<data.count) : Data()
    lock.withLock { logs[key]?.read = data.count }
    let text = String(decoding: new, as: UTF8.self)
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init).filter { !$0.isEmpty }
    return (["ok logs \(key): \(lines.count) new line\(lines.count == 1 ? "" : "s")"] + lines.suffix(400).map { "| " + $0 })
      .joined(separator: "\n")
  }

  static func clipboard(_ text: String?) throws -> String {
    let process = Process()
    #if os(macOS)
    process.executableURL = URL(fileURLWithPath: text == nil ? "/usr/bin/pbpaste" : "/usr/bin/pbcopy")
    #elseif os(Windows)
    process.executableURL = URL(fileURLWithPath: "C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe")
    process.arguments = text == nil ? ["-NoProfile", "-Command", "Get-Clipboard"] : ["-NoProfile", "-Command", "$input | Set-Clipboard"]
    #else
    process.executableURL = URL(fileURLWithPath: "/usr/bin/xclip")
    process.arguments = text == nil ? ["-selection", "clipboard", "-o"] : ["-selection", "clipboard"]
    #endif
    let output = Pipe()
    let input = Pipe()
    process.standardOutput = output
    process.standardInput = input
    do { try process.run() } catch { throw JobRunner.Failed("no clipboard tool on this host (\(process.executableURL?.path ?? ""))") }
    if let text {
      input.fileHandleForWriting.write(Data(text.utf8))
    }
    try? input.fileHandleForWriting.close()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    if let text { return "ok clipboard set \(text.count) characters" }
    let value = String(decoding: data, as: UTF8.self)
    return "ok clipboard \(value.count) characters\n" + value.split(separator: "\n", omittingEmptySubsequences: false).map { "| " + $0 }.joined(separator: "\n")
  }
  #endif
}
