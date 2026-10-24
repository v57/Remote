import Foundation
import RemoteCore

/// Which peers this device has approved, by certificate fingerprint. A host keeps the viewers it let in; a viewer
/// keeps the hosts it paired with. (Vault takes this over later, so approvals follow the user's devices.)
public protocol TrustStore: AnyObject, Sendable {
  func isTrusted(_ fingerprint: String) -> Bool
  func trust(_ fingerprint: String, name: String)
  func revoke(_ fingerprint: String)
  var trusted: [String: String] { get }
}

public final class MemoryTrustStore: TrustStore, @unchecked Sendable {
  private let lock = NSLock()
  private var entries: [String: String]

  public init(_ entries: [String: String] = [:]) { self.entries = entries }

  public func isTrusted(_ fingerprint: String) -> Bool { lock.withLock { entries[fingerprint] != nil } }
  public func trust(_ fingerprint: String, name: String) { lock.withLock { entries[fingerprint] = name } }
  public func revoke(_ fingerprint: String) { _ = lock.withLock { entries.removeValue(forKey: fingerprint) } }
  public var trusted: [String: String] { lock.withLock { entries } }
}

public final class DefaultsTrustStore: TrustStore, @unchecked Sendable {
  private let key: String
  private let defaults: UserDefaults
  private let lock = NSLock()

  public init(key: String, defaults: UserDefaults = .standard) {
    self.key = key
    self.defaults = defaults
  }

  public var trusted: [String: String] { lock.withLock { defaults.dictionary(forKey: key) as? [String: String] ?? [:] } }
  public func isTrusted(_ fingerprint: String) -> Bool { trusted[fingerprint] != nil }
  public func trust(_ fingerprint: String, name: String) { update { $0[fingerprint] = name } }
  public func revoke(_ fingerprint: String) { update { $0[fingerprint] = nil } }

  private func update(_ change: (inout [String: String]) -> Void) {
    lock.withLock {
      var entries = defaults.dictionary(forKey: key) as? [String: String] ?? [:]
      change(&entries)
      defaults.set(entries, forKey: key)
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

/// Approvals in a JSON file, written on every change: for a console host that usually ends by being killed, before
/// UserDefaults would have saved.
public final class FileTrustStore: TrustStore, @unchecked Sendable {
  private let url: URL
  private let lock = NSLock()
  private var entries: [String: String]

  public init(url: URL) {
    self.url = url
    entries = (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: url))) ?? [:]
  }

  public func isTrusted(_ fingerprint: String) -> Bool { lock.withLock { entries[fingerprint] != nil } }
  public func trust(_ fingerprint: String, name: String) { update { $0[fingerprint] = name } }
  public func revoke(_ fingerprint: String) { update { $0[fingerprint] = nil } }
  public var trusted: [String: String] { lock.withLock { entries } }

  private func update(_ change: (inout [String: String]) -> Void) {
    lock.withLock {
      change(&entries)
      try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try? JSONEncoder().encode(entries).write(to: url, options: .atomic)
    }
  }
}
