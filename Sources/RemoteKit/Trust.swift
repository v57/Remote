import Foundation
import RemoteCore

/// A peer this device has approved. A host keeps the viewers it let in; a viewer keeps the hosts it verified.
public struct TrustEntry: Codable, Sendable, Equatable {
  /// The peer's certificate fingerprint.
  public var fingerprint: String
  public var name: String
  /// On a viewer: the endpoints and devices this host is pinned to (`RemoteViewer.hostKey`). A host never reads them.
  public var endpoints: [String]

  public init(fingerprint: String, name: String, endpoints: [String] = []) {
    self.fingerprint = fingerprint
    self.name = name
    self.endpoints = endpoints
  }
}

/// Which peers this device has approved, by certificate fingerprint.
public protocol TrustStore: AnyObject, Sendable {
  var entries: [TrustEntry] { get }
  /// Adds an entry, or replaces the one with its fingerprint.
  func save(_ entry: TrustEntry)
  func revoke(_ fingerprint: String)
}

extension TrustStore {
  public func entry(_ fingerprint: String) -> TrustEntry? { entries.first { $0.fingerprint == fingerprint } }
  public func isTrusted(_ fingerprint: String) -> Bool { entry(fingerprint) != nil }
  /// Approves a peer, keeping what's known about it already.
  public func trust(_ fingerprint: String, name: String) {
    save(TrustEntry(fingerprint: fingerprint, name: name, endpoints: entry(fingerprint)?.endpoints ?? []))
  }
  public var trusted: [String: String] {
    Dictionary(entries.map { ($0.fingerprint, $0.name) }, uniquingKeysWith: { first, _ in first })
  }
}

/// What a viewer's store says about the certificate that answered at an endpoint.
public enum HostPin: Sendable, Equatable {
  /// The pin for this endpoint, or a host the user verified before, now at a new address.
  case verified
  /// Nothing known: the user has to compare a code.
  case new
  /// This endpoint is pinned to another certificate: a reinstall, or someone answering in its place.
  case changed(pinned: String)
}

extension TrustStore {
  public func check(host fingerprint: String, at key: String) -> HostPin {
    if !key.isEmpty, let pinned = entries.first(where: { $0.endpoints.contains(key) }) {
      return pinned.fingerprint == fingerprint ? .verified : .changed(pinned: pinned.fingerprint)
    }
    return isTrusted(fingerprint) ? .verified : .new
  }

  /// Pins the host to this endpoint, once the user verified it.
  public func pin(host fingerprint: String, name: String, at key: String) {
    let known = entry(fingerprint)
    var entry = known ?? TrustEntry(fingerprint: fingerprint, name: name)
    if !key.isEmpty, !entry.endpoints.contains(key) { entry.endpoints.append(key) }
    if entry != known { save(entry) }
  }

  /// Forgets whichever host this endpoint is pinned to, so the next connection starts over with a code. The user
  /// asks for this after the changed-key message.
  public func forgetHost(at key: String) {
    for entry in entries where entry.endpoints.contains(key) { revoke(entry.fingerprint) }
  }
}

public final class MemoryTrustStore: TrustStore, @unchecked Sendable {
  private let lock = NSLock()
  private var stored: [String: TrustEntry]

  public init(_ entries: [String: String] = [:]) {
    stored = entries.reduce(into: [:]) { $0[$1.key] = TrustEntry(fingerprint: $1.key, name: $1.value) }
  }

  public var entries: [TrustEntry] { lock.withLock { Array(stored.values) } }
  public func save(_ entry: TrustEntry) { lock.withLock { stored[entry.fingerprint] = entry } }
  public func revoke(_ fingerprint: String) { _ = lock.withLock { stored.removeValue(forKey: fingerprint) } }
}

public final class DefaultsTrustStore: TrustStore, @unchecked Sendable {
  private let key: String
  private let defaults: UserDefaults
  private let lock = NSLock()

  public init(key: String, defaults: UserDefaults = .standard) {
    self.key = key
    self.defaults = defaults
  }

  public var entries: [TrustEntry] { lock.withLock { load() } }
  public func save(_ entry: TrustEntry) {
    update {
      $0.removeAll { $0.fingerprint == entry.fingerprint }
      $0.append(entry)
    }
  }
  public func revoke(_ fingerprint: String) { update { $0.removeAll { $0.fingerprint == fingerprint } } }

  private func load() -> [TrustEntry] {
    defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([TrustEntry].self, from: $0) } ?? []
  }

  private func update(_ change: (inout [TrustEntry]) -> Void) {
    lock.withLock {
      var list = load()
      change(&list)
      defaults.set(try? JSONEncoder().encode(list), forKey: key)
    }
  }
}

public enum PairingCode {
  /// Six digits both screens show on first contact, derived from both certificates, so a device in the middle
  /// would show a different code.
  public static func make(_ a: String, _ b: String) -> String {
    let joined = [a, b].sorted().joined(separator: ":")
    let digest = SHA256Digest.hash(Data(joined.utf8))
    let value = digest.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
    return String(format: "%06u", value % 1_000_000)
  }
}

/// The agent token as it travels: a proof over both certificates, in each direction, so it's only good on this pair
/// of devices and the token itself stays home. A viewer that sends one tells any host it reaches nothing it can use;
/// a host that answers has shown it knows the token, which is as good as a code for that viewer. The token should be
/// random: someone answering as the host can guess at it offline.
public enum AgentToken {
  public static func viewerProof(token: String, viewer: String, host: String) -> Data {
    proof(token, "viewer", viewer, host)
  }

  public static func hostProof(token: String, viewer: String, host: String) -> Data {
    proof(token, "host", viewer, host)
  }

  private static func proof(_ token: String, _ side: String, _ viewer: String, _ host: String) -> Data {
    var message = WireWriter()
    message.string("v57.remote.agent-token.1")
    message.string(side)
    message.string(viewer)
    message.string(host)
    return Data(SHA256Digest.hmac(key: Data(token.utf8), message.data))
  }
}

/// Approvals in a JSON file, written on every change: for a console host that usually ends by being killed, before
/// UserDefaults would have saved.
public final class FileTrustStore: TrustStore, @unchecked Sendable {
  private let url: URL
  private let lock = NSLock()
  private var stored: [TrustEntry]

  public init(url: URL) {
    self.url = url
    stored = (try? JSONDecoder().decode([TrustEntry].self, from: Data(contentsOf: url))) ?? []
  }

  public var entries: [TrustEntry] { lock.withLock { stored } }
  public func save(_ entry: TrustEntry) {
    update {
      $0.removeAll { $0.fingerprint == entry.fingerprint }
      $0.append(entry)
    }
  }
  public func revoke(_ fingerprint: String) { update { $0.removeAll { $0.fingerprint == fingerprint } } }

  private func update(_ change: (inout [TrustEntry]) -> Void) {
    lock.withLock {
      change(&stored)
      try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try? JSONEncoder().encode(stored).write(to: url, options: .atomic)
    }
  }
}
