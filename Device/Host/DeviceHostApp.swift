import LocalAuthentication
import SwiftUI
import UserNotifications

/// The UI test bundle's host: XCUITest needs an app to attach the runner to. The agent drives other apps through
/// `XCUIApplication(bundleIdentifier:)`, so this one only says what it is, and asks for a permission when launched
/// with `-RequestNotifications` or `-RequestFaceID`: a system alert to try the agent's SpringBoard taps on without
/// touching a real app (`remote-cli --ios <device> "launch dev.v57.remote.device -RequestNotifications"`).
@main
struct DeviceHostApp: App {
  var body: some Scene {
    WindowGroup {
      VStack(spacing: 8) {
        Text("Remote device agent").font(.headline)
        Text("Started from a Mac with remote-cli --ios; stops by itself when idle.")
          .font(.footnote).foregroundStyle(.secondary)
      }
      .padding()
      .task { await ask() }
    }
  }

  func ask() async {
    let arguments = ProcessInfo.processInfo.arguments
    if arguments.contains("-RequestNotifications") {
      _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge])
    }
    if arguments.contains("-RequestFaceID") {
      _ = try? await LAContext().evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: "Try the agent")
    }
  }
}
