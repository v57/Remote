#if os(Linux)
import CRemoteLinux
import Foundation
import RemoteCore

/// This device's long-lived identity on Linux: a self-signed P-256 certificate and its key as PEM files in
/// ~/.local/share/v57/Remote (the key readable by the user alone), as `DeviceIdentity` keeps one in the keychain on
/// Apple platforms. Viewers pair with its fingerprint (SHA-256 of the certificate).
public final class LinuxIdentity: @unchecked Sendable {
  public let certificateFile: String
  public let keyFile: String
  public let fingerprint: String
  public let name: String

  init(certificateFile: String, keyFile: String, der: Data, name: String) {
    self.certificateFile = certificateFile
    self.keyFile = keyFile
    self.name = name
    fingerprint = SHA256Digest.hex(der)
  }

  public static let defaultLabel = "identity"

  /// Where Remote keeps its files: $XDG_DATA_HOME/v57/Remote, else ~/.local/share/v57/Remote.
  public static var directory: URL {
    let environment = ProcessInfo.processInfo.environment
    let base = environment["XDG_DATA_HOME"].map { URL(fileURLWithPath: $0) }
      ?? URL(fileURLWithPath: environment["HOME"] ?? NSTemporaryDirectory()).appendingPathComponent(".local/share")
    return base.appendingPathComponent("v57/Remote")
  }

  public static func loadOrCreate(label: String = defaultLabel, name: String) throws -> LinuxIdentity {
    let directory = Self.directory
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let certificate = directory.appendingPathComponent("\(label).crt").path
    let key = directory.appendingPathComponent("\(label).key").path
    if !FileManager.default.fileExists(atPath: certificate) || !FileManager.default.fileExists(atPath: key) {
      guard rl_identity_create(certificate, key, name) == 0 else {
        throw LinuxError.identity("couldn't write a certificate to \(directory.path)")
      }
    }
    var length = 0
    guard let der = rl_identity_der(certificate, &length) else {
      throw LinuxError.identity("\(certificate) isn't a certificate")
    }
    defer { rl_free(der) }
    return LinuxIdentity(certificateFile: certificate, keyFile: key, der: Data(bytes: der, count: length), name: name)
  }
}
#endif
