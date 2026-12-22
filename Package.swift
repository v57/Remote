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
#if os(Windows) || os(Linux) || V57_ANDROID
let isApple = false
#else
let isApple = true
#endif
let apple = TargetDependencyCondition.when(platforms: [Platform.macOS, Platform.iOS])

/// The layers every platform builds; Apple frameworks sit behind `canImport` inside them.
var targets: [Target] = [
  // Reed-Solomon's inner loop in C: fast even in Debug builds.
  .target(name: "RemoteFECKernel"),
  // Private macOS interfaces (virtual displays, SkyLight input), Objective-C so their declarations can be written down;
  // an empty stub elsewhere, since SwiftPM resolves conditional dependencies on every platform.
  .target(name: "RemoteMacPrivate", exclude: isApple ? ["Stub.c"] : ["RemoteMacPrivate.m"]),
  .target(name: "RemoteCore", dependencies: ["RemoteFECKernel"], swiftSettings: library),
  .target(name: "RemoteTransport", dependencies: ["RemoteCore"], swiftSettings: library),
  // The agent tools' pictures and sounds (Ideas/Remote Agents.md): sheets, crops, comparisons, timelines, PNG, the
  // job language. Pure Swift, so every host runs it.
  // Pixel and audio loops: optimized in debug builds too, or a capture's report takes seconds instead of a moment.
  .target(
    name: "RemoteInspect", dependencies: ["RemoteCore"],
    swiftSettings: library + [.unsafeFlags(["-O"], .when(configuration: .debug))]),
  .target(
    name: "RemoteCapture",
    dependencies: ["RemoteCore", "RemoteInspect", .target(name: "RemoteMacPrivate", condition: apple)],
    swiftSettings: library),
  .target(name: "RemoteCodec", dependencies: ["RemoteCore"], swiftSettings: library),
  .target(
    name: "RemoteInput", dependencies: ["RemoteCore", .target(name: "RemoteMacPrivate", condition: apple)],
    swiftSettings: library),
  .target(
    name: "RemoteKit",
    dependencies: ["RemoteCore", "RemoteTransport", "RemoteCapture", "RemoteCodec", "RemoteInput", "RemoteInspect"],
    swiftSettings: library),
  .testTarget(name: "RemoteCoreTests", dependencies: ["RemoteCore"], swiftSettings: library),
  .testTarget(name: "RemoteInspectTests", dependencies: ["RemoteInspect"], swiftSettings: library),
]
var products: [Product] = [
  .library(name: "RemoteCore", targets: ["RemoteCore"]),
  .library(name: "RemoteTransport", targets: ["RemoteTransport"]),
  .library(name: "RemoteInspect", targets: ["RemoteInspect"]),
  .library(name: "RemoteCapture", targets: ["RemoteCapture"]),
  .library(name: "RemoteCodec", targets: ["RemoteCodec"]),
  .library(name: "RemoteInput", targets: ["RemoteInput"]),
  .library(name: "RemoteKit", targets: ["RemoteKit"]),
]
var dependencies: [Package.Dependency] = []

#if os(Windows)
// The Windows host: msquic (the copy .NET ships) for QUIC the Apple viewers speak, Media Foundation's H.264
// encoder, GDI capture and SendInput.
targets += [
  .target(
    name: "CRemoteWindows",
    cSettings: [.define("WIN32_LEAN_AND_MEAN"), .define("COBJMACROS"), .define("UNICODE"), .define("_UNICODE")],
    linkerSettings: [
      .linkedLibrary("mfplat"), .linkedLibrary("mfuuid"), .linkedLibrary("mf"), .linkedLibrary("ole32"),
      .linkedLibrary("user32"), .linkedLibrary("gdi32"), .linkedLibrary("crypt32"), .linkedLibrary("dwmapi"),
      .linkedLibrary("bcrypt"), .linkedLibrary("ncrypt"),
      .linkedLibrary("strmiids"),
    ]),
  .target(name: "RemoteWindows", dependencies: ["RemoteKit", "CRemoteWindows"], swiftSettings: library),
  .executableTarget(name: "RemoteHostWindows", dependencies: ["RemoteWindows"], swiftSettings: library),
  // The viewer: a window showing a Mac's (or another PC's) screen, with its input.
  .executableTarget(
    name: "RemoteViewerWindows", dependencies: ["RemoteWindows"], swiftSettings: library,
    linkerSettings: [.unsafeFlags(["-Xlinker", "/SUBSYSTEM:WINDOWS", "-Xlinker", "/ENTRY:mainCRTStartup"])]),
  // A plain Win32 edit box that logs what it gets, for checking the host's input (as RemoteTestTarget on the Mac).
  .executableTarget(
    name: "RemoteTestTargetWindows", swiftSettings: library,
    linkerSettings: [.linkedLibrary("user32"), .linkedLibrary("gdi32"), .unsafeFlags(["-Xlinker", "/SUBSYSTEM:WINDOWS", "-Xlinker", "/ENTRY:mainCRTStartup"])]),
]
products += [
  .executable(name: "RemoteHostWindows", targets: ["RemoteHostWindows"]),
  .executable(name: "RemoteViewerWindows", targets: ["RemoteViewerWindows"]),
]
// RemoteUI on v57's SwiftUI (WinUI), over the Windows host and viewer: the Remote app's screens (the app itself is the
// package in App/: SwiftUI's Windows/scripts/build-app.ps1 -PackagePath <App> -Product RemoteWinUI).
targets += [
  .target(
    name: "RemoteUI",
    dependencies: [
      "RemoteKit", "RemoteWindows", .product(name: "ComponentKit", package: "Component"),
      .product(name: "SwiftUI", package: "SwiftUI"),
    ],
    swiftSettings: ui),
]
products += [.library(name: "RemoteUI", targets: ["RemoteUI"])]
dependencies += [v57("Component"), v57("SwiftUI")]
#elseif os(Linux)
// The Linux host and viewer: msquic (Microsoft's libmsquic package, loaded at run time) for QUIC the Apple side speaks,
// x264 and libavcodec, and an X11 desktop (XGetImage/MIT-SHM capture, XTest input, a plain window for the viewer).
// apt: libmsquic libx264-dev libavcodec-dev libswscale-dev libxtst-dev libxext-dev libssl-dev.
targets += [
  // QUIC and the device identity, which Android shares.
  .target(
    name: "CRemoteQUIC", exclude: ["msquic"], linkerSettings: [.linkedLibrary("crypto"), .linkedLibrary("dl")]),
  .target(name: "RemoteQUIC", dependencies: ["RemoteKit", "CRemoteQUIC"], swiftSettings: library),
  .target(
    name: "CRemoteLinux",
    linkerSettings: [
      .linkedLibrary("x264"), .linkedLibrary("avcodec"), .linkedLibrary("avutil"), .linkedLibrary("swscale"),
      .linkedLibrary("X11"), .linkedLibrary("Xext"), .linkedLibrary("Xtst"),
    ]),
  .target(
    name: "RemoteLinux", dependencies: ["RemoteKit", "RemoteQUIC", "CRemoteQUIC", "CRemoteLinux"],
    swiftSettings: library),
  .executableTarget(name: "RemoteHostLinux", dependencies: ["RemoteLinux"], swiftSettings: library),
  .executableTarget(name: "RemoteViewerLinux", dependencies: ["RemoteLinux"], swiftSettings: library),
]
products += [
  .executable(name: "RemoteHostLinux", targets: ["RemoteHostLinux"]),
  .executable(name: "RemoteViewerLinux", targets: ["RemoteViewerLinux"]),
]
// RemoteUI on v57's SwiftUI (GTK), over the Linux host and viewer: the Remote app's screens (the app itself is the
// package in App/: cd App && V57_LOCAL=1 swift build --product Remote).
targets += [
  .target(
    name: "RemoteUI",
    dependencies: [
      "RemoteKit", "RemoteLinux", .product(name: "ComponentKit", package: "Component"),
      .product(name: "SwiftUI", package: "SwiftUI"),
    ],
    swiftSettings: ui),
]
products += [.library(name: "RemoteUI", targets: ["RemoteUI"])]
dependencies += [v57("Component"), v57("SwiftUI"), v57("Platform")]
#elseif V57_ANDROID
// The Android viewer: msquic and OpenSSL built by Scripts/build-msquic-android.sh (not in git; run it once before the
// first build for Android), MediaCodec drawing into a native view, and the identity sealed by the Android Keystore. The
// app is the package in App/: SwiftUI's Android/scripts/build-app --package-path <App> --product RemoteAndroid.
targets += [
  .binaryTarget(name: "MsQuic", path: "Binary/MsQuic-android.artifactbundle"),
  .target(name: "CRemoteQUIC", dependencies: ["MsQuic"], exclude: ["msquic"]),
  .target(name: "RemoteQUIC", dependencies: ["RemoteKit", "CRemoteQUIC"], swiftSettings: library),
  .target(name: "CRemoteAndroid", linkerSettings: [.linkedLibrary("mediandk"), .linkedLibrary("android")]),
  .target(
    name: "RemoteAndroid",
    dependencies: [
      "RemoteKit", "RemoteQUIC", "CRemoteAndroid", .product(name: "SecretService", package: "SwiftUI"),
    ],
    swiftSettings: library),
  .target(
    name: "RemoteUI",
    dependencies: [
      "RemoteKit", "RemoteAndroid", .product(name: "ComponentKit", package: "Component"),
      .product(name: "SwiftUI", package: "SwiftUI"), .product(name: "SwiftUIPortability", package: "SwiftUI"),
    ],
    swiftSettings: ui),
]
products += [.library(name: "RemoteUI", targets: ["RemoteUI"])]
dependencies += [v57("Component"), v57("SwiftUI"), v57("Platform")]
#else
targets += [
  // The user's devices and approvals in Vault (Apple platforms: the device key is the Secure Enclave's).
  .target(
    name: "RemoteVault", dependencies: ["RemoteKit", .product(name: "VaultKit", package: "Vault")],
    swiftSettings: library),
  .target(
    name: "RemoteUI",
    dependencies: ["RemoteKit", "RemoteVault", .product(name: "ComponentKit", package: "Component")],
    swiftSettings: ui),
  // A throwaway window that logs the events it gets, for the background-input and window-capture tests.
  .executableTarget(name: "RemoteTestTarget", swiftSettings: library),
  // A scriptable viewer for agents: connects to a host, sends input, takes screenshots (macOS only).
  .executableTarget(
    name: "RemoteCLI",
    dependencies: [
      .target(name: "RemoteCore", condition: .when(platforms: [.macOS])),
      .target(name: "RemoteTransport", condition: .when(platforms: [.macOS])),
      .target(name: "RemoteKit", condition: .when(platforms: [.macOS])),
      .target(name: "RemoteInspect", condition: .when(platforms: [.macOS])),
    ],
    swiftSettings: library),
  .testTarget(name: "RemoteCLITests", dependencies: ["RemoteCLI", "RemoteInspect"], swiftSettings: library),
  .testTarget(
    name: "RemoteKitTests",
    dependencies: ["RemoteKit", "RemoteTransport", "RemoteCodec", "RemoteCapture", "RemoteInput", "RemoteTestTarget"],
    swiftSettings: library),
]
products += [
  .library(name: "RemoteUI", targets: ["RemoteUI"]), .executable(name: "remote-cli", targets: ["RemoteCLI"]),
]
dependencies += [v57("Component"), v57("Platform"), v57("Vault")]
#endif

#if !os(Windows)
// Bonjour browsing (and advertising on Linux) through Platform's PlatformDiscovery: dns_sd on Apple platforms, the
// avahi-daemon on Linux (`apt install libavahi-client-dev`), Android's NsdManager.
for target in targets where target.name == "RemoteTransport" {
  target.dependencies.append(.product(name: "PlatformDiscovery", package: "Platform"))
}
#endif

let package = Package(
  name: "Remote",
  platforms: [.macOS(.v14), .iOS(.v17)],
  products: products,
  dependencies: dependencies,
  targets: targets
)
