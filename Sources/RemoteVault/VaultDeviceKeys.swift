import CryptoKit
import Foundation
import RemoteCore
import RemoteKit
import VaultKit

/// The user's devices as the vault lists them: each one's key (`VaultDeviceKey`, the Secure Enclave's, one per device)
/// is what proves it to another of them, with no code. Removing a device from the vault ends that.
public final class VaultDeviceKeys: DeviceKeys, @unchecked Sendable {
  private let store: VaultStore

  /// Nil when the vault's store can't open here.
  public init?(store: VaultStore? = VaultStore.shared) {
    guard let store else { return nil }
    self.store = store
  }

  public func sign(_ message: Data) -> DeviceProof? {
    guard let key = try? VaultIdentity.key(), let signature = try? key.signature(for: message) else { return nil }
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
    let devices = (try? store.records(VaultDeviceKey.self)) ?? []
    return devices.contains { $0.publicKey.split(whereSeparator: \.isWhitespace).dropFirst().first == Substring(encoded) }
  }

  /// Puts this device's key where the user's other devices find it (it writes only when something changed).
  @MainActor public func publish() { try? store.publishDeviceKey() }
}
