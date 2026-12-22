#if canImport(Security)
import CryptoKit
import Foundation
import Security

/// This device's long-lived TLS identity: a P-256 key in the keychain and a self-signed certificate for it.
/// Peers recognize each other by the certificate's SHA-256 fingerprint, approved once by the user.
///
/// Whoever holds the key can pose as this device, so it can't be read out: in a build with a keychain of its own (a
/// team-signed app) the key is made inside the Secure Enclave where there is one, and no other app can reach it. A
/// build without one (`swift test`, remote-cli, a Debug Mac app) keeps a software key marked not extractable in the
/// login keychain, which asks before another program may use it.
public struct DeviceIdentity: @unchecked Sendable {
  public let identity: SecIdentity
  public let certificate: SecCertificate
  public let fingerprint: String
  public let label: String

  public static let defaultLabel = "dev.v57.remote.identity"

  /// Where the app keeps its identity. In the login keychain a key answers without asking only to the signature that
  /// made it (its designated requirement), so each signer gets its own: a Developer ID build sharing one with a Debug
  /// build (Apple Development) asked for the keychain password at every handshake, both sides of a connection to itself.
  public static var appLabel: String {
    #if os(macOS)
    if !usesOwnKeychain, let signer = signerTag { return "\(defaultLabel).\(signer)" }
    #endif
    return defaultLabel
  }

  /// Loads the identity stored under `label`, creating it on first use.
  public static func loadOrCreate(label: String = appLabel, name: String) throws -> DeviceIdentity {
    if let existing = try load(label: label) { return existing }
    // The identity every login-keychain build used to share belongs to one of them; removing it needs no password.
    if label == appLabel, label != defaultLabel { delete(label: defaultLabel) }
    return try create(label: label, name: name)
  }

  #if os(macOS)
  /// A short hash of this build's designated requirement, which the login keychain's access list holds for a key's
  /// maker: the same for every build of one signing identity, and a new one per build when ad-hoc signed (a cdhash).
  static let signerTag: String? = {
    var code: SecCode?
    var staticCode: SecStaticCode?
    var requirement: SecRequirement?
    var text: CFString?
    guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
      SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
      SecCodeCopyDesignatedRequirement(staticCode, [], &requirement) == errSecSuccess, let requirement,
      SecRequirementCopyString(requirement, [], &text) == errSecSuccess, let text
    else { return nil }
    return SHA256.hash(data: Data((text as String).utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
  }()
  #endif

  /// The app's own keychain group (its application identifier), so the key stays out of a group it shares with the
  /// other apps. Nil when this build can't use that keychain.
  static let ownGroup: String? = {
    #if os(macOS)
    guard let task = SecTaskCreateFromSelf(nil) else { return nil }
    return SecTaskCopyValueForEntitlement(task, "com.apple.application-identifier" as CFString, nil) as? String
    #else
    // iOS names no group of its own: the default one, which starts with the team, gives the prefix.
    let probe: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "dev.v57.remote.probe",
      kSecAttrAccount as String: "probe", kSecAttrAccessible as String: kSecAttrAccessibleAlwaysThisDeviceOnly,
      kSecReturnAttributes as String: true,
    ]
    var item: CFTypeRef?
    let status = SecItemAdd(probe as CFDictionary, &item)
    SecItemDelete(
      [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "dev.v57.remote.probe"] as CFDictionary)
    guard status == errSecSuccess, let group = (item as? [String: Any])?[kSecAttrAccessGroup as String] as? String,
      let dot = group.firstIndex(of: "."), let bundle = Bundle.main.bundleIdentifier
    else { return nil }
    return "\(group[..<dot]).\(bundle)"
    #endif
  }()

  /// Whether this build keeps its identity in the data-protection keychain; each build uses one keychain only, so a
  /// signed app never reaches for what a Debug build left in the login keychain.
  private static var usesOwnKeychain: Bool {
    #if os(macOS)
    ownGroup != nil
    #else
    true
    #endif
  }

  /// What every keychain call of this build adds to its query.
  private static var keychain: [String: Any] {
    guard usesOwnKeychain else { return [:] }
    var query: [String: Any] = [kSecUseDataProtectionKeychain as String: true]
    if let ownGroup { query[kSecAttrAccessGroup as String] = ownGroup }
    return query
  }

  public static func load(label: String) throws -> DeviceIdentity? {
    let query = keychain.merging([
      kSecClass as String: kSecClassCertificate,
      kSecAttrLabel as String: label,
      kSecReturnRef as String: true,
    ]) { _, new in new }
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
    if !usesOwnKeychain {
      var identity: SecIdentity?
      guard SecIdentityCreateWithCertificate(nil, certificate, &identity) == errSecSuccess else { return nil }
      return identity
    }
    #endif
    let query = keychain.merging([
      kSecClass as String: kSecClassIdentity,
      kSecMatchLimit as String: kSecMatchLimitAll,
      kSecReturnRef as String: true,
    ]) { _, new in new }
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
  }

  public static func create(label: String, name: String) throws -> DeviceIdentity {
    let key = try enclaveKey(label: label) ?? softwareKey(label: label)
    let cert = try SelfSignedCertificate.make(key: key, commonName: name)
    let add = keychain.merging([
      kSecClass as String: kSecClassCertificate,
      kSecValueRef as String: cert,
      kSecAttrLabel as String: label,
    ]) { _, new in new }
    let status = SecItemAdd(add as CFDictionary, nil)
    guard status == errSecSuccess || status == errSecDuplicateItem else { throw IdentityError.keychain(status) }
    #if os(macOS)
    if !usesOwnKeychain {
      // The login keychain labels a new certificate with its common name whatever the label says, so `load` never
      // found it and every launch made a new identity; the label is set again afterwards.
      SecItemUpdate(
        [kSecClass as String: kSecClassCertificate, kSecValueRef as String: cert] as CFDictionary,
        [kSecAttrLabel as String: label] as CFDictionary)
    }
    #endif
    guard let identity = identity(for: cert) else { throw IdentityError.keychain(errSecItemNotFound) }
    return DeviceIdentity(identity: identity, certificate: cert, fingerprint: fingerprint(of: cert), label: label)
  }

  /// A key made inside the Secure Enclave, in a build whose keychain can keep one: nil when it can't (no enclave, the
  /// simulator, no keychain of its own), and the software key takes over. The host has to answer with the screen
  /// locked, so it works whenever the device has been unlocked once since it started.
  private static func enclaveKey(label: String) -> SecKey? {
    guard usesOwnKeychain, SecureEnclave.isAvailable,
      let access = SecAccessControlCreateWithFlags(
        nil, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, .privateKeyUsage, nil)
    else { return nil }
    var attributes = keyAttributes(label: label)
    attributes[kSecAttrTokenID as String] = kSecAttrTokenIDSecureEnclave
    var privateKey = attributes[kSecPrivateKeyAttrs as String] as! [String: Any]
    privateKey[kSecAttrAccessControl as String] = access
    attributes[kSecPrivateKeyAttrs as String] = privateKey
    var error: Unmanaged<CFError>?
    let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error)
    transportLog(key != nil ? "a new identity in the Secure Enclave" : "no Secure Enclave key: \(error!.takeRetainedValue())")
    return key
  }

  private static func softwareKey(label: String) throws -> SecKey {
    var attributes = keyAttributes(label: label)
    var privateKey = attributes[kSecPrivateKeyAttrs as String] as! [String: Any]
    privateKey[kSecAttrIsExtractable as String] = false
    attributes[kSecPrivateKeyAttrs as String] = privateKey
    var error: Unmanaged<CFError>?
    guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
      throw error!.takeRetainedValue() as Error
    }
    return key
  }

  private static func keyAttributes(label: String) -> [String: Any] {
    var privateKey: [String: Any] = [
      kSecAttrIsPermanent as String: true,
      kSecAttrApplicationTag as String: Data(label.utf8),
    ]
    if let group = keychain[kSecAttrAccessGroup as String] { privateKey[kSecAttrAccessGroup as String] = group }
    return keychain.merging([
      kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
      kSecAttrKeySizeInBits as String: 256,
      kSecAttrLabel as String: label,
      kSecPrivateKeyAttrs as String: privateKey,
    ]) { _, new in new }
  }

  /// Removes the key and certificate (tests, or resetting this device).
  public static func delete(label: String) {
    for itemClass in [kSecClassKey, kSecClassCertificate] {
      SecItemDelete(
        keychain.merging([kSecClass as String: itemClass, kSecAttrLabel as String: label]) { _, new in new } as CFDictionary)
    }
  }

  public static func fingerprint(of certificate: SecCertificate) -> String {
    let der = SecCertificateCopyData(certificate) as Data
    return SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
  }
}

public enum IdentityError: LocalizedError, Equatable {
  case keychain(OSStatus)
  case certificate

  public var errorDescription: String? {
    switch self {
    case .keychain(let status):
      let reason = SecCopyErrorMessageString(status, nil) as String? ?? "unknown error"
      return "This device's key couldn't be read from the keychain or saved to it: \(reason) (\(status))"
    case .certificate: return "This device's certificate couldn't be made."
    }
  }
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
