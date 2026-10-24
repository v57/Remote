// swift-tools-version: 6.4
import PackageDescription

// Each layer is its own library so it can be swapped while testing (Ideas/Remote Stack.md):
// RemoteCore holds the interfaces and the wire protocol; capture, codec, transport and input each implement them;
// RemoteKit wires a host and a viewer session together; RemoteUI is the SwiftUI layer.

/// Another v57 repository: GitHub's main branch, or the checkout next to this one with `V57_LOCAL=1`.
func v57(_ name: String) -> Package.Dependency {
  Context.environment["V57_LOCAL"] == nil
    ? .package(url: "https://github.com/v57/\(name).git", branch: "main") : .package(path: "../\(name)")
}

let library: [SwiftSetting] = [.swiftLanguageMode(.v6)]
let ui: [SwiftSetting] = [.swiftLanguageMode(.v6), .defaultIsolation(MainActor.self)]

let package = Package(
  name: "Remote",
  platforms: [.macOS(.v14), .iOS(.v17)],
  products: [
    .library(name: "RemoteCore", targets: ["RemoteCore"]),
    .library(name: "RemoteTransport", targets: ["RemoteTransport"]),
    .library(name: "RemoteCapture", targets: ["RemoteCapture"]),
    .library(name: "RemoteCodec", targets: ["RemoteCodec"]),
    .library(name: "RemoteInput", targets: ["RemoteInput"]),
    .library(name: "RemoteKit", targets: ["RemoteKit"]),
    .library(name: "RemoteUI", targets: ["RemoteUI"]),
  ],
  dependencies: [v57("Component")],
  targets: [
    // Reed-Solomon's inner loop in C: fast even in Debug builds.
    .target(name: "RemoteFECKernel"),
    .target(name: "RemoteCore", dependencies: ["RemoteFECKernel"], swiftSettings: library),
    .target(name: "RemoteTransport", dependencies: ["RemoteCore"], swiftSettings: library),
    // Private macOS interfaces (virtual displays, SkyLight input), Objective-C so their declarations can be written down.
    .target(name: "RemoteMacPrivate"),
    .target(name: "RemoteCapture", dependencies: ["RemoteCore", "RemoteMacPrivate"], swiftSettings: library),
    .target(name: "RemoteCodec", dependencies: ["RemoteCore"], swiftSettings: library),
    .target(name: "RemoteInput", dependencies: ["RemoteCore", "RemoteMacPrivate"], swiftSettings: library),
    .target(
      name: "RemoteKit",
      dependencies: ["RemoteCore", "RemoteTransport", "RemoteCapture", "RemoteCodec", "RemoteInput"],
      swiftSettings: library),
    .target(
      name: "RemoteUI", dependencies: ["RemoteKit", .product(name: "ComponentKit", package: "Component")],
      swiftSettings: ui),
    // A throwaway window that logs the events it gets, for the background-input and window-capture tests.
    .executableTarget(name: "RemoteTestTarget", swiftSettings: library),
    .testTarget(name: "RemoteCoreTests", dependencies: ["RemoteCore"], swiftSettings: library),
    .testTarget(
      name: "RemoteKitTests",
      dependencies: ["RemoteKit", "RemoteTransport", "RemoteCodec", "RemoteCapture", "RemoteInput", "RemoteTestTarget"],
      swiftSettings: library),
  ]
)
