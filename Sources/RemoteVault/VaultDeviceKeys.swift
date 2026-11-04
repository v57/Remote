import CryptoKit
import Foundation
import RemoteCore
import RemoteKit
import VaultKit

/// The user's devices as the vault lists them: each one's key (`VaultDeviceKey`, the Secure Enclave's, one per device)
/// is what proves it to another of them, with no code. Removing a device from the vault ends that.
public final class VaultDeviceKeys: DeviceKeys, @unchecked Sendable {
  private let store: VaultStore

  /// Nil when this build has no access to the vault: without the team's keychain (a Debug Mac app) the vault's keys are
  /// out of reach, and asking for them would have the login keychain prompt.
  public init?() {
    guard VaultKeychain.isShared, let store = VaultStore.shared else { return nil }
    self.store = store
  }

  init(store: VaultStore) { self.store = store }

  public func sign(_ message: Data) -> DeviceProof? {
    // Called during a handshake, with nobody to ask: a key that needs the user signs only inside a window it already has.
    guard let key = try? VaultIdentity.key(), let signature = try? VaultIdentity.signature(for: message, key: key) else {
      return nil
    }
    return DeviceProof(publicKey: key.publicKey.rawRepresentation, signature: signature.rawRepresentation)
  }

  public func verify(_ proof: DeviceProof, of message: Data) -> Bool {
    guard let key = try? P256.Signing.PublicKey(rawRepresentation: proof.publicKey),
      let signature = try? P256.Signing.ECDSASignature(rawRepresentation: proof.signature),
      key.isValidSignature(signature, for: message)
    else { return false }
    return isDevice(proof.publicKey)
  }

  /// Whether a raw P-256 key is one of the user's devices: their records carry `authorized_keys` lines.
  func isDevice(_ rawKey: Data) -> Bool {
    let blob = SSHWire.string("ecdsa-sha2-nistp256") + SSHWire.string("nistp256") + SSHWire.string(Data([0x04]) + rawKey)
    let encoded = blob.base64EncodedString()
    let devices = (try? store.trustedDeviceKeys()) ?? []
    return devices.contains { $0.publicKey.split(whereSeparator: \.isWhitespace).dropFirst().first == Substring(encoded) }
  }

  /// Whether signing now would need the user: the key is one that asks, and this app has no window open.
  public static var mustAskBeforeSigning: Bool { !VaultIdentity.canSignWithoutAsking }

  /// For what the user just clicked: opens the window a device key that needs the user signs in, asking if it has to. A no
  /// isn't an error here: the proof is left out and the other side asks for a code.
  public static func confirmPresence(reason: String) async {
    try? await VaultIdentity.confirmPresence(reason: reason)
  }

  /// Puts this device's key where the user's other devices find it (it writes only when something changed).
  @MainActor public func publish() { try? store.publishDeviceKey() }
}

/// One entry this device signed, as a vault record: its id names the device, so each device keeps its own list and
/// another's, which syncs along with the rest of the vault, never replaces it.
struct VaultRemoteTrust: VaultRecord {
  static let kind = "remote-trust"

  var id: String
  var scope: String
  var device: String
  /// `SignedTrustRecord` as JSON.
  var record: String

  init(id: String, scope: String, device: String, record: String) {
    self.id = id
    self.scope = scope
    self.device = device
    self.record = record
  }

  init(id: String, values: [String: JSONValue]) {
    self.id = id
    scope = values["scope"]?.stringValue ?? ""
    device = values["device"]?.stringValue ?? ""
    record = values["record"]?.stringValue ?? ""
  }

  var values: [String: JSONValue] { ["scope": .string(scope), "device": .string(device), "record": .string(record)] }
}

/// Approvals in the vault, for `SignedTrustStore`: this device's key signs them, so nothing written to the store or
/// its folder counts.
public final class VaultTrustRecords: TrustRecords, @unchecked Sendable {
  private let store: VaultStore
  private let scope: String
  private let device: String

  init(store: VaultStore, scope: String, device: String) {
    self.store = store
    self.scope = scope
    self.device = device
  }

  /// A store of approvals signed with this device's key: in the vault, or in a file of this app's in a build without
  /// the team's keychain (a Debug Mac app), which can't reach the vault's keys. Nil when there's no key to sign with.
  public static func store(scope: String) -> (any TrustStore)? {
    guard let signer = DeviceTrustSigner.shared else {
      remoteLog("trust", "no signing key: approvals last for this run")
      return nil
    }
    if VaultKeychain.isShared, let store = VaultStore.shared {
      return SignedTrustStore(
        scope: scope, signer: signer, records: VaultTrustRecords(store: store, scope: scope, device: signer.device))
    }
    let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("dev.v57.remote")
    let records = FileTrustRecords(url: folder.appendingPathComponent("trusted-\(scope).json"))
    return SignedTrustStore(scope: scope, signer: signer, records: records)
  }

  public var all: [SignedTrustRecord] {
    ((try? store.records(VaultRemoteTrust.self)) ?? []).compactMap { record in
      guard record.scope == scope, record.device == device else { return nil }
      return try? JSONDecoder().decode(SignedTrustRecord.self, from: Data(record.record.utf8))
    }
  }

  public func put(_ record: SignedTrustRecord) {
    guard let json = try? JSONEncoder().encode(record) else { return }
    do {
      try store.save(
        VaultRemoteTrust(
          id: id(record.entry.fingerprint), scope: scope, device: device, record: String(decoding: json, as: UTF8.self)))
    } catch {
      remoteLog("trust", "couldn't keep \(record.entry.name) in the vault: \(error)")
    }
  }

  public func remove(fingerprint: String) { try? store.delete(id: id(fingerprint)) }

  private func id(_ fingerprint: String) -> String { "remote-trust.\(scope).\(device).\(fingerprint)" }
}

/// Signs approvals with this device's key from the vault: the Secure Enclave's, which no other process can use outside
/// the team's apps. Where it has no enclave key to use (the simulator, an Intel Mac, a build without the team's
/// keychain, like a Debug Mac app, whose login keychain asks before another program may read it), a key kept in the
/// keychain for this device. A signed build whose enclave fails signs nothing, rather than falling back to a weaker key.
public struct DeviceTrustSigner: TrustSigner {
  private enum Key: @unchecked Sendable {
    case enclave(SecureEnclave.P256.Signing.PrivateKey)
    case software(P256.Signing.PrivateKey)
  }

  private let key: Key
  /// This key, to tell this device's records from others'.
  public let device: String

  /// Nil when the key can't be read or made.
  public static let shared: DeviceTrustSigner? = {
    do {
      if SecureEnclave.isAvailable, VaultKeychain.isShared {
        return DeviceTrustSigner(key: .enclave(try VaultIdentity.key()))
      }
      return DeviceTrustSigner(key: .software(try softwareKey()))
    } catch {
      remoteLog("trust", "no key to sign approvals with: \(error)")
      return nil
    }
  }()

  private init(key: Key) {
    self.key = key
    let publicKey =
      switch key {
      case .enclave(let key): key.publicKey.rawRepresentation
      case .software(let key): key.publicKey.rawRepresentation
      }
    device = SHA256.hash(data: publicKey).prefix(8).map { String(format: "%02x", $0) }.joined()
  }

  private static func softwareKey() throws -> P256.Signing.PrivateKey {
    let keychain = VaultKeychain(service: "dev.v57.remote.trust")
    if let raw = try keychain.read("signing-key", options: .thisDevice) {
      return try P256.Signing.PrivateKey(rawRepresentation: raw)
    }
    let key = P256.Signing.PrivateKey()
    try keychain.addNew(
      key.rawRepresentation, account: "signing-key", options: .init(synchronizable: false, label: "Remote approvals"))
    return key
  }

  public func sign(_ message: Data) -> Data? {
    switch key {
    case .enclave(let key): try? VaultIdentity.signature(for: message, key: key).rawRepresentation
    case .software(let key): try? key.signature(for: message).rawRepresentation
    }
  }

  public func isValid(_ signature: Data, of message: Data) -> Bool {
    guard let signature = try? P256.Signing.ECDSASignature(rawRepresentation: signature) else { return false }
    return switch key {
    case .enclave(let key): key.publicKey.isValidSignature(signature, for: message)
    case .software(let key): key.publicKey.isValidSignature(signature, for: message)
    }
  }
}
