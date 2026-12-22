#if os(Android)
import Foundation
import RemoteCore
import RemoteKit
@_exported import RemoteQUIC
import SecretService

/// This device's identity on Android: a certificate and its key among the app's secrets, sealed by the Android Keystore
/// (SwiftUI's `SecretService`), and what they sign in the app's private folder.
public enum AndroidIdentity {
  private static let service = "dev.v57.remote"
  private static let account = "identity"

  /// Where Remote keeps its files: the app's own folder, which no other app reads.
  public static var directory: URL {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? URL(fileURLWithPath: NSHomeDirectory())
    return base.appendingPathComponent("Remote")
  }

  public static func loadOrCreate(name: String) throws -> QUICIdentity {
    if let kept = try SecretService.read(service: service, account: account) {
      guard let identity = QUICIdentity(storage: .pkcs12(kept), name: name) else {
        throw QUICError.identity("the one kept can't be read")
      }
      return identity
    }
    guard let made = QUICIdentity.makePKCS12(name: name), let identity = QUICIdentity(storage: .pkcs12(made), name: name)
    else { throw QUICError.identity("couldn't make a certificate") }
    try SecretService.write(made, service: service, account: account, label: "Remote")
    return identity
  }

  /// Approvals signed with this identity's key, in a file of the app's. Nothing counts without the key.
  public static func trustStore(scope: String, file: String, name: String) -> any TrustStore {
    let directory = Self.directory
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    guard let identity = try? loadOrCreate(name: name) else { return MemoryTrustStore() }
    return identity.trustStore(scope: scope, file: directory.appendingPathComponent(file))
  }
}
#endif
