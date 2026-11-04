#if os(Linux)
import CRemoteLinux
import Foundation
import RemoteCore
import RemoteKit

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

  /// Approvals signed with this identity's key, in a file beside it. Nothing counts without the key.
  public static func trustStore(scope: String, file: String, name: String) -> any TrustStore {
    guard let identity = try? loadOrCreate(name: name) else { return MemoryTrustStore() }
    return SignedTrustStore(
      scope: scope, signer: IdentityTrustSigner(identity: identity),
      records: FileTrustRecords(url: directory.appendingPathComponent(file)))
  }
}

/// Signs with the identity's key file. The file keeps out other users; a process of this user can read it, and so can
/// sign, since Linux has nothing that holds a key for one program.
struct IdentityTrustSigner: TrustSigner {
  let identity: LinuxIdentity

  func sign(_ message: Data) -> Data? {
    var length = 0
    let signature = message.withUnsafeBytes {
      rl_identity_sign(identity.keyFile, $0.bindMemory(to: UInt8.self).baseAddress, $0.count, &length)
    }
    guard let signature else { return nil }
    defer { rl_free(signature) }
    return Data(bytes: signature, count: length)
  }

  func isValid(_ signature: Data, of message: Data) -> Bool {
    message.withUnsafeBytes { message in
      signature.withUnsafeBytes { signature in
        rl_identity_verify(
          identity.certificateFile, message.bindMemory(to: UInt8.self).baseAddress, message.count,
          signature.bindMemory(to: UInt8.self).baseAddress, signature.count) == 1
      }
    }
  }
}
#endif
