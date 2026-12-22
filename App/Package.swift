// swift-tools-version: 6.4
import PackageDescription

// The Remote apps, all of them but their entry points: Remote.xcodeproj (at the repository's root) builds
// Sources/Remote/RemoteMain.swift into the Mac app and Sources/RemoteMobile/RemoteMobileMain.swift into the iPhone and
// iPad app, with Resources (their Info.plists); on Linux and Windows the Remote target below builds RemoteMain.swift, on Android the
// RemoteMobile one RemoteMobileMain.swift.
// The kits (RemoteUI and the layers under it) are the package one folder up, which other repositories can depend on
// without the app.

/// Another v57 repository: GitHub's main branch, or the checkout next to this one with `V57_LOCAL=1`.
func v57(_ name: String) -> Package.Dependency {
  Context.environment["V57_LOCAL"] == nil
    ? .package(url: "https://github.com/v57/\(name).git", branch: "main") : .package(path: "../../\(name)")
}

/// This repository's kits, the package at "..": SwiftPM names a path dependency after its folder, which is Remote in
/// the main checkout and the worktree's own name in a worktree.
let kits = String(Context.packageDirectory.split(whereSeparator: { $0 == "/" || $0 == "\\" }).dropLast().last ?? "Remote")

/// The apps' settings (as their Xcode targets had them).
let app: [SwiftSetting] = [
  .swiftLanguageMode(.v6), .defaultIsolation(MainActor.self), .enableUpcomingFeature("ApproachableConcurrency"),
  .enableUpcomingFeature("MemberImportVisibility"),
]
let appDependencies: [Target.Dependency] = [
  .product(name: "RemoteUI", package: kits), .product(name: "ComponentKit", package: "Component"),
]

let package = Package(
  name: "RemoteApp",
  platforms: [.macOS(.v14), .iOS(.v17)],
  products: [.library(name: "RemoteApp", targets: ["RemoteApp"])],
  // This repository's kits, and the shared design.
  dependencies: [.package(path: ".."), v57("Component")],
  targets: [
    // The Mac app (host and viewer), and the Linux and Windows apps.
    .target(name: "RemoteApp", dependencies: appDependencies, swiftSettings: app),
  ])

#if os(Windows) || os(Linux) || V57_ANDROID
// Off Apple platforms SwiftUI is v57/SwiftUI. Only here: on Apple platforms the apps use Apple's SwiftUI, and
// v57/SwiftUI (with its swift-syntax) stays out of the package graph Xcode resolves.
package.dependencies += [v57("SwiftUI")]
for target in package.targets where target.name == "RemoteApp" {
  target.dependencies += [.product(name: "SwiftUI", package: "SwiftUI")]
}
#if os(Windows)
// The app: a DLL the SwiftUI WinUI host loads (SwiftUI's Windows/scripts/build-app.ps1 -PackagePath <this App folder>
// -Product RemoteWinUI).
package.targets.append(
  .target(
    name: "Remote", dependencies: ["RemoteApp", .product(name: "SwiftUI", package: "SwiftUI")], swiftSettings: app))
package.products.append(.library(name: "RemoteWinUI", type: .dynamic, targets: ["Remote"]))
#elseif os(Linux)
// The app on SwiftUI's GTK backend (V57_LOCAL=1 swift build --product Remote).
package.targets.append(
  .executableTarget(
    name: "Remote", dependencies: ["RemoteApp", .product(name: "SwiftUI", package: "SwiftUI")], swiftSettings: app))
package.products.append(.executable(name: "Remote", targets: ["Remote"]))
#elseif V57_ANDROID
// The viewer the iPhone and iPad have, in place of the host's app: a shared library the Kotlin host loads (SwiftUI's
// Android/scripts/build-app --package-path <this folder> --product RemoteAndroid).
package.targets = [
  .target(
    name: "RemoteMobileApp", dependencies: appDependencies + [.product(name: "SwiftUI", package: "SwiftUI")],
    swiftSettings: app),
  .target(
    name: "RemoteMobile", dependencies: ["RemoteMobileApp", .product(name: "SwiftUI", package: "SwiftUI")],
    swiftSettings: app),
]
package.products = [.library(name: "RemoteAndroid", type: .dynamic, targets: ["RemoteMobile"])]
#endif
#else
// The iPhone and iPad app (a viewer): iOS-only code, an empty module on the Mac (where swift build builds it too).
package.targets.append(.target(name: "RemoteMobileApp", dependencies: appDependencies, swiftSettings: app))
package.products.append(.library(name: "RemoteMobileApp", targets: ["RemoteMobileApp"]))
#endif
