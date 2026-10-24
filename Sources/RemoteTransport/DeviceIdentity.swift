#if canImport(Security)
import CryptoKit
import Foundation
import Security

/// This device's long-lived TLS identity: a P-256 key in the keychain and a self-signed certificate for it.
/// Peers recognize each other by the certificate's SHA-256 fingerprint, approved once by the user.
public struct DeviceIdentity: @unchecked Sendable {
  public let identity: SecIdentity
  public let certificate: SecCertificate
  public let fingerprint: String
  public let label: String

  public static let defaultLabel = "dev.v57.remote.identity"

  /// Loads the identity stored under `label`, creating it on first use.
  public static func loadOrCreate(label: String = defaultLabel, name: String) throws -> DeviceIdentity {
    if let existing = try load(label: label) { return existing }
    return try create(label: label, name: name)
  }

  public static func load(label: String) throws -> DeviceIdentity? {
    let query: [String: Any] = [
      kSecClass as String: kSecClassCertificate,
      kSecAttrLabel as String: label,
      kSecReturnRef as String: true,
    ]
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let item, CFGetTypeID(item) == SecCertificateGetTypeID() else {
      throw IdentityError.keychain(status)
    }
    let cert = item as! SecCertificate
    guard let identity = identity(for: cert) else { return nil }
    return DeviceIdentity(identity: identity, certificate: cert, fingerprint: fingerprint(of: cert), label: label)
  }

  /// The identity pairing `certificate` with its private key in the keychain.
  static func identity(for certificate: SecCertificate) -> SecIdentity? {
    #if os(macOS)
    var identity: SecIdentity?
    guard SecIdentityCreateWithCertificate(nil, certificate, &identity) == errSecSuccess else { return nil }
    return identity
    #else
    let query: [String: Any] = [
      kSecClass as String: kSecClassIdentity,
      kSecMatchLimit as String: kSecMatchLimitAll,
      kSecReturnRef as String: true,
    ]
    var items: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &items) == errSecSuccess,
      let identities = items as? [SecIdentity]
    else { return nil }
    let wanted = SecCertificateCopyData(certificate) as Data
    return identities.first { identity in
      var cert: SecCertificate?
      return SecIdentityCopyCertificate(identity, &cert) == errSecSuccess
        && cert.map { SecCertificateCopyData($0) as Data } == wanted
    }
    #endif
  }

  public static func create(label: String, name: String) throws -> DeviceIdentity {
    let attributes: [String: Any] = [
      kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
      kSecAttrKeySizeInBits as String: 256,
      kSecAttrLabel as String: label,
      kSecPrivateKeyAttrs as String: [
        kSecAttrIsPermanent as String: true,
        kSecAttrApplicationTag as String: Data(label.utf8),
      ],
    ]
    var error: Unmanaged<CFError>?
    guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
      throw error!.takeRetainedValue() as Error
    }
    let cert = try SelfSignedCertificate.make(key: key, commonName: name)
    let add: [String: Any] = [
      kSecClass as String: kSecClassCertificate,
      kSecValueRef as String: cert,
      kSecAttrLabel as String: label,
    ]
    let status = SecItemAdd(add as CFDictionary, nil)
    guard status == errSecSuccess || status == errSecDuplicateItem else { throw IdentityError.keychain(status) }
    #if os(macOS)
    // The login keychain labels a new certificate with its common name whatever the label says, so `load` never
    // found it and every launch made a new identity; the label is set again afterwards.
    SecItemUpdate(
      [kSecClass as String: kSecClassCertificate, kSecValueRef as String: cert] as CFDictionary,
      [kSecAttrLabel as String: label] as CFDictionary)
    #endif
    guard let identity = identity(for: cert) else { throw IdentityError.keychain(errSecItemNotFound) }
    return DeviceIdentity(identity: identity, certificate: cert, fingerprint: fingerprint(of: cert), label: label)
  }

  /// Removes the key and certificate (tests, or resetting this device).
  public static func delete(label: String) {
    for itemClass in [kSecClassKey, kSecClassCertificate] {
      SecItemDelete([kSecClass as String: itemClass, kSecAttrLabel as String: label] as CFDictionary)
    }
  }

  public static func fingerprint(of certificate: SecCertificate) -> String {
    let der = SecCertificateCopyData(certificate) as Data
    return SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
  }
}

public enum IdentityError: Error, Equatable {
  case keychain(OSStatus)
  case certificate
}

/// A minimal X.509 v3 certificate (ECDSA P-256 with SHA-256), signed by its own key. Nothing validates it against a
/// CA; peers pin its fingerprint.
enum SelfSignedCertificate {
  static func make(key: SecKey, commonName: String) throws -> SecCertificate {
    guard let publicKey = SecKeyCopyPublicKey(key) else { throw IdentityError.certificate }
    var error: Unmanaged<CFError>?
    guard let point = SecKeyCopyExternalRepresentation(publicKey, &error) as Data? else {
      throw error!.takeRetainedValue() as Error
    }
    let ecdsaWithSHA256 = DER.sequence(DER.oid([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02]))
    let ecP256 = DER.sequence(
      DER.oid([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01]), DER.oid([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07]))
    let name = DER.sequence(DER.set(DER.sequence(DER.oid([0x55, 0x04, 0x03]), DER.utf8(commonName))))
    let now = Date()
    let tbs = DER.sequence(
      DER.tlv(0xA0, DER.integer([2])),
      DER.integer((0..<16).map { _ in UInt8.random(in: 0...255) }),
      ecdsaWithSHA256,
      name,
      DER.sequence(DER.time(now.addingTimeInterval(-86_400)), DER.time(now.addingTimeInterval(86_400 * 365 * 30))),
      name,
      DER.sequence(ecP256, DER.bitString(Array(point)))
    )
    guard
      let signature = SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, Data(tbs) as CFData, &error)
        as Data?
    else { throw error!.takeRetainedValue() as Error }
    let der = DER.sequence(tbs, ecdsaWithSHA256, DER.bitString(Array(signature)))
    guard let cert = SecCertificateCreateWithData(nil, Data(der) as CFData) else { throw IdentityError.certificate }
    return cert
  }
}

enum DER {
  static func length(_ n: Int) -> [UInt8] {
    if n < 0x80 { return [UInt8(n)] }
    var bytes: [UInt8] = []
    var v = n
    while v > 0 {
      bytes.insert(UInt8(v & 0xFF), at: 0)
      v >>= 8
    }
    return [0x80 | UInt8(bytes.count)] + bytes
  }
  static func tlv(_ tag: UInt8, _ body: [UInt8]) -> [UInt8] { [tag] + length(body.count) + body }
  static func sequence(_ parts: [UInt8]...) -> [UInt8] { tlv(0x30, parts.flatMap { $0 }) }
  static func set(_ parts: [UInt8]...) -> [UInt8] { tlv(0x31, parts.flatMap { $0 }) }
  static func oid(_ bytes: [UInt8]) -> [UInt8] { tlv(0x06, bytes) }
  static func utf8(_ s: String) -> [UInt8] { tlv(0x0C, Array(s.utf8)) }
  static func bitString(_ b: [UInt8]) -> [UInt8] { tlv(0x03, [0] + b) }
  static func integer(_ bytes: [UInt8]) -> [UInt8] {
    var b = bytes
    while b.count > 1, b[0] == 0, b[1] < 0x80 { b.removeFirst() }
    if let first = b.first, first >= 0x80 { b.insert(0, at: 0) }
    return tlv(0x02, b)
  }
  static func time(_ date: Date) -> [UInt8] {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(identifier: "UTC")
    f.dateFormat = "yyyyMMddHHmmss'Z'"
    return tlv(0x18, Array(f.string(from: date).utf8))
  }
}
#endif
