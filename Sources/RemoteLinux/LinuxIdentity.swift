#if os(Linux)
import CRemoteQUIC
import Foundation
import RemoteCore
import RemoteKit
@_exported import RemoteQUIC

/// This device's identity on Linux: PEM files in ~/.local/share/v57/Remote (the key readable by the user alone).
public enum LinuxIdentity {
  public static let defaultLabel = "identity"

  /// Where Remote keeps its files: $XDG_DATA_HOME/v57/Remote, else ~/.local/share/v57/Remote.
  public static var directory: URL {
    let environment = ProcessInfo.processInfo.environment
    let base = environment["XDG_DATA_HOME"].map { URL(fileURLWithPath: $0) }
      ?? URL(fileURLWithPath: environment["HOME"] ?? NSTemporaryDirectory()).appendingPathComponent(".local/share")
    return base.appendingPathComponent("v57/Remote")
  }

  public static func loadOrCreate(label: String = defaultLabel, name: String) throws -> QUICIdentity {
    let directory = Self.directory
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let certificate = directory.appendingPathComponent("\(label).crt").path
    let key = directory.appendingPathComponent("\(label).key").path
    if !FileManager.default.fileExists(atPath: certificate) || !FileManager.default.fileExists(atPath: key) {
      guard rl_identity_create(certificate, key, name) == 0 else {
        throw QUICError.identity("couldn't write a certificate to \(directory.path)")
      }
    }
    guard let identity = QUICIdentity(storage: .files(certificate: certificate, key: key), name: name) else {
      throw QUICError.identity("\(certificate) isn't a certificate")
    }
    return identity
  }

  /// Approvals signed with this identity's key, in a file beside it. Nothing counts without the key.
  public static func trustStore(scope: String, file: String, name: String) -> any TrustStore {
    guard let identity = try? loadOrCreate(name: name) else { return MemoryTrustStore() }
    return identity.trustStore(scope: scope, file: directory.appendingPathComponent(file))
  }
}

public enum LinuxError: Error, CustomStringConvertible {
  case encoder(Int32)
  case display

  public var description: String {
    switch self {
    case .encoder(let status): "No H.264 encoder: \(status)"
    case .display: "Can't open the X display (is DISPLAY set?)"
    }
  }
}
#endif
