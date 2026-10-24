// swift-tools-version: 6.4
import PackageDescription

// Each layer is its own library so it can be swapped while testing (Ideas/Remote Stack.md):
// RemoteCore holds the interfaces and the wire protocol; capture, codec, transport and input each implement them;
// RemoteKit wires a host and a viewer session together; RemoteUI is the SwiftUI layer.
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
  targets: [
    .target(name: "RemoteCore", swiftSettings: library),
    .target(name: "RemoteTransport", dependencies: ["RemoteCore"], swiftSettings: library),
    .target(name: "RemoteCapture", dependencies: ["RemoteCore"], swiftSettings: library),
    .target(name: "RemoteCodec", dependencies: ["RemoteCore"], swiftSettings: library),
    .target(name: "RemoteInput", dependencies: ["RemoteCore"], swiftSettings: library),
    .target(
      name: "RemoteKit",
      dependencies: ["RemoteCore", "RemoteTransport", "RemoteCapture", "RemoteCodec", "RemoteInput"],
      swiftSettings: library),
    .target(name: "RemoteUI", dependencies: ["RemoteKit"], swiftSettings: ui),
    .testTarget(name: "RemoteCoreTests", dependencies: ["RemoteCore"], swiftSettings: library),
    .testTarget(
      name: "RemoteKitTests", dependencies: ["RemoteKit", "RemoteTransport", "RemoteCodec", "RemoteCapture"],
      swiftSettings: library),
  ]
)
