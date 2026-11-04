import Foundation
import Observation
import RemoteCore
import RemoteKit

/// The approval dialog's requests: `PairingQueue`, and the moment between one and the next, so a click meant for one
/// doesn't land on the one that replaces it.
@MainActor @Observable
public final class PairingPrompt {
  public private(set) var shown: RemoteHost.PairingRequest?
  @ObservationIgnored private var queue = PairingQueue()
  @ObservationIgnored private var inGap = false
  private static let gap: Duration = .milliseconds(400)

  public init() {}

  public func add(_ request: RemoteHost.PairingRequest) {
    queue.add(request)
    showNext()
  }

  public func withdraw(_ id: UUID) {
    if queue.withdraw(id) { startGap() }
    shown = queue.shown
  }

  /// The user's answer to a request they saw; nil turns it away. Does nothing if it isn't on screen any more.
  public func answer(_ id: UUID, grant: Grant?) {
    guard let request = queue.take(id) else { return }
    shown = nil
    if let grant {
      // Approving remembers the viewer, signed with this device's key.
      Device.whileSigning("remember this viewer") { request.approve(grant) }
    } else {
      request.deny()
    }
    startGap()
  }

  public func clear() {
    queue.removeAll()
    shown = nil
  }

  private func startGap() {
    inGap = true
    Task {
      try? await Task.sleep(for: Self.gap)
      inGap = false
      showNext()
    }
  }

  private func showNext() {
    guard !inGap else { return }
    queue.showNext()
    shown = queue.shown
  }
}
