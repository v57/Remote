import Foundation
import Network

/// One request from the Mac: a verb and whichever fields it takes. JSON, one per line.
struct AgentRequest: Decodable, Sendable {
  var token: String?
  var verb: String
  var bundle: String?
  var arguments: [String]?
  var environment: [String: String]?
  var target: AgentPoint?
  var to: AgentPoint?
  var text: String?
  var key: String?
  var modifiers: [String]?
  var duration: Double?
  var timeout: Double?
  var gone: Bool?
  var dx: Double?
  var dy: Double?
  var direction: String?
  var orientation: String?
  var scale: Double?
  var system: Bool?
  var all: Bool?
  /// Debugging: touches through XCUICoordinate instead of the synthesizer, or in this interface orientation.
  var coordinates: Bool?
  var interface: Int?
}

/// A place on the screen: an element (`label`: its label, identifier or value, or `@3` from the last listing) or a
/// point (`x`, `y` in points from the screen's top-left, or fractions of the screen when `fraction`).
struct AgentPoint: Codable, Sendable {
  var label: String?
  var x: Double?
  var y: Double?
  var fraction: Bool?
}

/// An element as RemoteCore's `UIElement` decodes it, plus its identifier.
struct AgentElement: Codable, Sendable {
  var role: String
  var label: String
  var value: String
  var identifier: String
  var x: Double
  var y: Double
  var width: Double
  var height: Double
  var depth: Int
  var enabled: Bool
  var selected: Bool
  var focused: Bool
}

struct AgentResponse: Encodable, Sendable {
  var ok = true
  var message: String?
  var error: String?
  var elements: [AgentElement]?
  /// A screenshot, base64 PNG.
  var png: String?
  var info: [String: String]?
}

/// Takes requests over TCP and hands them to the test's main thread, which runs XCUITest (it must). One
/// connection at a time is usual, but any number may be open; requests run in the order they arrive.
final class AgentServer: @unchecked Sendable {
  struct Job {
    var request: AgentRequest
    var reply: @Sendable (AgentResponse) -> Void
  }

  private let queue = DispatchQueue(label: "remote.device.agent")
  private let lock = NSLock()
  private var jobs: [Job] = []
  private var listener: NWListener?
  private let token: String
  private let localHost: String?

  /// `localHost` (the device's CoreDevice tunnel address) turns away connections that came any other way (Wi-Fi,
  /// cellular): only the Mac the device is paired with gets in. Every request carries `token` as well.
  init(token: String, localHost: String?) {
    self.token = token
    self.localHost = localHost
  }

  func start(port: UInt16) throws {
    let parameters = NWParameters.tcp
    parameters.allowLocalEndpointReuse = true
    let listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port)!)
    let ready = DispatchSemaphore(value: 0)
    final class Box: @unchecked Sendable { var error: NWError? }
    let box = Box()
    listener.stateUpdateHandler = { state in
      switch state {
      case .ready: ready.signal()
      case .failed(let error):
        box.error = error
        ready.signal()
      default: break
      }
    }
    listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
    listener.start(queue: queue)
    _ = ready.wait(timeout: .now() + 10)
    if let error = box.error { throw error }
    self.listener = listener
  }

  func stop() {
    listener?.cancel()
    listener = nil
  }

  /// The next request, if one is waiting.
  func next() -> Job? {
    lock.withLock { jobs.isEmpty ? nil : jobs.removeFirst() }
  }

  private func accept(_ connection: NWConnection) {
    connection.stateUpdateHandler = { [weak self, localHost] state in
      guard case .ready = state, let self else { return }
      // Only connections that came through the CoreDevice tunnel, to the device's own tunnel address.
      if let localHost, !localHost.isEmpty {
        var local: String?
        if case .hostPort(let host, _)? = connection.currentPath?.localEndpoint { local = Self.address(host) }
        guard local == Self.address(NWEndpoint.Host(localHost)) else {
          print("remote-device-agent refused a connection to \(local ?? "?") from \(connection.endpoint)")
          connection.cancel()
          return
        }
      }
      self.receive(connection, buffer: Data())
    }
    connection.start(queue: queue)
  }

  /// A host as text, without an interface suffix, so `fd32::1%utun12` and `fd32::1` compare equal.
  static func address(_ host: NWEndpoint.Host) -> String {
    let text: String =
      switch host {
      case .ipv6(let a): "\(a)"
      case .ipv4(let a): "\(a)"
      case .name(let n, _): n
      @unknown default: "\(host)"
      }
    return String(text.prefix { $0 != "%" }).lowercased()
  }

  private func receive(_ connection: NWConnection, buffer: Data) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, complete, error in
      guard let self else { return }
      var buffer = buffer
      if let data { buffer.append(data) }
      while let newline = buffer.firstIndex(of: 0x0A) {
        let line = buffer[buffer.startIndex..<newline]
        buffer = Data(buffer[buffer.index(after: newline)...])
        self.handle(line: Data(line), on: connection)
      }
      if complete || error != nil {
        connection.cancel()
        return
      }
      self.receive(connection, buffer: buffer)
    }
  }

  private func handle(line: Data, on connection: NWConnection) {
    let reply: @Sendable (AgentResponse) -> Void = { response in
      var data = (try? JSONEncoder().encode(response)) ?? Data(#"{"ok":false,"error":"encoding"}"#.utf8)
      data.append(0x0A)
      connection.send(content: data, completion: .contentProcessed { _ in })
    }
    guard let request = try? JSONDecoder().decode(AgentRequest.self, from: line) else {
      reply(AgentResponse(ok: false, error: "bad request"))
      return
    }
    guard Self.same(request.token ?? "", token) else {
      reply(AgentResponse(ok: false, error: "wrong token"))
      connection.cancel()
      return
    }
    lock.withLock { jobs.append(Job(request: request, reply: reply)) }
  }

  /// Constant-time comparison, so the token can't be guessed a character at a time.
  static func same(_ a: String, _ b: String) -> Bool {
    let x = Array(a.utf8)
    let y = Array(b.utf8)
    guard x.count == y.count else { return false }
    var difference: UInt8 = 0
    for i in x.indices { difference |= x[i] ^ y[i] }
    return difference == 0
  }
}
