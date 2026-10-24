#if os(Windows)
import CRemoteWindows
import Foundation
import RemoteCore

/// This device's long-lived identity on Windows: a self-signed P-256 certificate with its key in the user's store
/// (CurrentUser\My, found by its friendly name), as `DeviceIdentity` keeps one in the keychain on Apple platforms.
/// Viewers pair with its fingerprint (SHA-256 of the certificate).
public final class WindowsIdentity: @unchecked Sendable {
  let certificate: UnsafeRawPointer
  public let fingerprint: String
  public let name: String

  init(certificate: UnsafeRawPointer, name: String) {
    self.certificate = certificate
    self.name = name
    var length = 0
    let der = rw_identity_der(certificate, &length)!
    fingerprint = SHA256Digest.hex(UnsafeBufferPointer(start: der, count: length))
  }

  deinit { rw_identity_free(certificate) }

  public static let defaultLabel = "dev.v57.remote.identity"

  public static func loadOrCreate(label: String = defaultLabel, name: String) throws -> WindowsIdentity {
    if let found = find(label) { return WindowsIdentity(certificate: found, name: name) }
    try create(label: label, name: name)
    guard let found = find(label) else { throw WindowsError.identity("the new certificate isn't in the store") }
    return WindowsIdentity(certificate: found, name: name)
  }

  private static func find(_ label: String) -> UnsafeRawPointer? {
    label.withCString(encodedAs: UTF16.self) { rw_identity_find($0) }
  }

  /// PowerShell's New-SelfSignedCertificate: a non-exportable P-256 key in the software key storage provider,
  /// valid 30 years, for TLS server and client use.
  private static func create(label: String, name: String) throws {
    let safeName = name.replacingOccurrences(of: "'", with: "")
    let command = """
      New-SelfSignedCertificate -CertStoreLocation Cert:\\CurrentUser\\My -Subject 'CN=\(safeName)' \
      -FriendlyName '\(label)' -KeyAlgorithm ECDSA_nistP256 -KeyExportPolicy NonExportable \
      -Provider 'Microsoft Software Key Storage Provider' -NotAfter (Get-Date).AddYears(30) \
      -TextExtension @('2.5.29.37={text}1.3.6.1.5.5.7.3.1,1.3.6.1.5.5.7.3.2') | Out-Null
      """
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe")
    process.arguments = ["-NoProfile", "-NonInteractive", "-Command", command]
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
      throw WindowsError.identity("New-SelfSignedCertificate exited with \(process.terminationStatus)")
    }
  }
}
#endif
