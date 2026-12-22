#if os(Linux) || os(Android)
import CRemoteQUIC
import Foundation
import RemoteCore
import RemoteKit

/// This device's long-lived identity where msquic does QUIC: a self-signed P-256 certificate and its key, as
/// `DeviceIdentity` keeps one in the keychain on Apple platforms. The other side pairs with its fingerprint (SHA-256 of
/// the certificate). The app says where it's kept: PEM files on Linux, a secret of the app's on Android.
public final class QUICIdentity: Sendable {
  public enum Storage: Sendable {
    case files(certificate: String, key: String)
    /// A PKCS #12 with no password, for whoever keeps it to encrypt.
    case pkcs12(Data)
  }

  public let storage: Storage
  public let fingerprint: String
  public let name: String

  /// Nil if there is no certificate there.
  public init?(storage: Storage, name: String) {
    var length = 0
    guard let der = storage.withCredential({ rl_identity_der($0, &length) }) else { return nil }
    defer { rl_identity_free(der) }
    self.storage = storage
    self.name = name
    fingerprint = SHA256Digest.hex(Data(bytes: der, count: length))
  }

  /// A new certificate and key, as a PKCS #12.
  public static func makePKCS12(name: String) -> Data? {
    var length = 0
    guard let bytes = rl_identity_create_pkcs12(name, &length) else { return nil }
    defer { rl_identity_free(bytes) }
    return Data(bytes: bytes, count: length)
  }

  /// Approvals signed with this identity's key, in `file`. Nothing counts without the key.
  public func trustStore(scope: String, file: URL) -> any TrustStore {
    SignedTrustStore(scope: scope, signer: IdentityTrustSigner(identity: self), records: FileTrustRecords(url: file))
  }

  func withCredential<Result>(_ body: (UnsafePointer<RLCredential>) -> Result) -> Result { storage.withCredential(body) }
}

extension QUICIdentity.Storage {
  func withCredential<Result>(_ body: (UnsafePointer<RLCredential>) -> Result) -> Result {
    switch self {
    case .files(let certificate, let key):
      return certificate.withCString { certificate in
        key.withCString { key in
          var credential = RLCredential(certificateFile: certificate, keyFile: key, pkcs12: nil, pkcs12Length: 0)
          return body(&credential)
        }
      }
    case .pkcs12(let data):
      return data.withUnsafeBytes { bytes in
        var credential = RLCredential(
          certificateFile: nil, keyFile: nil, pkcs12: bytes.bindMemory(to: UInt8.self).baseAddress,
          pkcs12Length: bytes.count)
        return body(&credential)
      }
    }
  }
}

/// Signs with the identity's key. On Linux the key's file keeps out other users; a process of this user can read it, and
/// so can sign, since Linux has nothing that holds a key for one program. On Android only the app can.
struct IdentityTrustSigner: TrustSigner {
  let identity: QUICIdentity

  func sign(_ message: Data) -> Data? {
    var length = 0
    let signature = identity.withCredential { credential in
      message.withUnsafeBytes {
        rl_identity_sign(credential, $0.bindMemory(to: UInt8.self).baseAddress, $0.count, &length)
      }
    }
    guard let signature else { return nil }
    defer { rl_identity_free(signature) }
    return Data(bytes: signature, count: length)
  }

  func isValid(_ signature: Data, of message: Data) -> Bool {
    identity.withCredential { credential in
      message.withUnsafeBytes { message in
        signature.withUnsafeBytes { signature in
          rl_identity_verify(
            credential, message.bindMemory(to: UInt8.self).baseAddress, message.count,
            signature.bindMemory(to: UInt8.self).baseAddress, signature.count) == 1
        }
      }
    }
  }
}
#endif
