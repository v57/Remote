#if os(macOS)
import AppKit
import CoreImage
import Foundation
import Testing
@testable import RemoteCapture
@testable import RemoteCore
@testable import RemoteInput
@testable import RemoteKit
@testable import RemoteTransport

/// Runs against RemoteTestTarget, a window this test starts and owns, never the user's apps. Off by default because
/// it needs Accessibility, post-event and Screen Recording access: `REMOTE_UI_TESTS=1 V57_LOCAL=1 swift test`.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["REMOTE_UI_TESTS"] == "1"))
struct WindowTests {
  final class Target {
    let process = Process()
    let log = FileManager.default.temporaryDirectory.appendingPathComponent("remote-target-\(UUID().uuidString).log")

    init(_ mode: [String] = []) throws {
      // The executable is built next to the test bundle; find it from the package root.
      let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
      let candidates = [".build/out/Products/Debug", ".build/debug"].map {
        root.appendingPathComponent($0).appendingPathComponent("RemoteTestTarget")
      }
      let executable = candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) } ?? candidates[0]
      // A bare executable activates itself at launch (stealing focus from the user); wrapped in an app bundle and
      // opened with `open -g`, it starts in the background like an app the user isn't using.
      let app = FileManager.default.temporaryDirectory.appendingPathComponent("RemoteTestTarget-\(UUID().uuidString).app")
      let macOS = app.appendingPathComponent("Contents/MacOS")
      try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
      try FileManager.default.copyItem(at: executable, to: macOS.appendingPathComponent("RemoteTestTarget"))
      let plist: [String: Any] = [
        "CFBundleExecutable": "RemoteTestTarget", "CFBundleIdentifier": "dev.v57.remote.test-target",
        "CFBundlePackageType": "APPL", "CFBundleName": "Remote Test Target",
      ]
      try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        .write(to: app.appendingPathComponent("Contents/Info.plist"))
      bundle = app
      process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
      process.arguments = ["-g", "-n", "-W", app.path, "--args", log.path] + mode
      try process.run()
    }

    var bundle: URL?
    /// The app's own pid (the launched process is `open`).
    var pid: Int32? {
      NSRunningApplication.runningApplications(withBundleIdentifier: "dev.v57.remote.test-target")
        .first { $0.bundleURL?.standardizedFileURL == bundle?.standardizedFileURL }?.processIdentifier
    }

    var lines: [String] { (try? String(contentsOf: log, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? [] }

    func window() async -> HostWindow? {
      for _ in 0..<50 {
        if let pid, let w = HostWindows.list().first(where: { $0.processID == pid }) { return w }
        try? await Task.sleep(for: .milliseconds(100))
      }
      return nil
    }

    deinit {
      if let pid { kill(pid, SIGTERM) }
      process.terminate()
      try? FileManager.default.removeItem(at: log)
      if let bundle { try? FileManager.default.removeItem(at: bundle) }
    }
  }

  /// A web page in an inactive app ignores raw clicks (each is a first click that only focuses the window) and runs
  /// no hover, as in Safari. In the background its elements are pressed through Accessibility instead; controlling
  /// like a local mouse (focus the window, then the real pointer) also hovers. That takes the focus and the
  /// pointer, so the test gives them back.
  @Test func webContentNeedsTheLocalMouse() async throws {
    let front = NSWorkspace.shared.frontmostApplication
    let saved = CGEvent(source: nil)?.location
    defer {
      if let saved { CGWarpMouseCursorPosition(saved) }
      front?.activate()
    }
    let target = try Target(["web"])
    let window = try #require(await target.window())
    #expect(await waitUntil { target.lines.contains("web loaded") })
    let geometry = CaptureGeometry(
      x: window.frame.minX, y: window.frame.minY, width: window.frame.width, height: window.frame.height,
      displayID: CGMainDisplayID(), processID: window.processID, windowID: window.id)

    // In the background the page's button is pressed through Accessibility: clicked, without focus or the pointer,
    // and nothing hovers.
    let background = MacInputInjector()
    for event in [
      InputEvent.pointerMove(x: 0.5, y: 0.5), .pointerButton(.left, down: true, x: 0.5, y: 0.5, clicks: 1),
      .pointerButton(.left, down: false, x: 0.5, y: 0.5, clicks: 1),
    ] { background.inject(event, into: geometry) }
    #expect(await waitUntil(3) { target.lines.contains("web click") })
    #expect(!target.lines.contains("web hover"))
    #expect(!target.lines.contains("activated"))
    #expect(NSWorkspace.shared.frontmostApplication?.processIdentifier == front?.processIdentifier)

    let local = MacInputInjector()
    local.controlsLikeLocalMouse = true
    // Moving onto the button hovers it, before any click.
    for step in 0...20 {
      let t = Float(step) / 20
      local.inject(.pointerMove(x: 0.02 + 0.48 * t, y: 0.05 + 0.45 * t), into: geometry)
      try? await Task.sleep(for: .milliseconds(16))
    }
    #expect(await waitUntil(3) { target.lines.contains("web hover") })
    let clicks = target.lines.filter { $0 == "web click" }.count
    local.inject(.pointerButton(.left, down: true, x: 0.5, y: 0.5, clicks: 1), into: geometry)
    local.inject(.pointerButton(.left, down: false, x: 0.5, y: 0.5, clicks: 1), into: geometry)
    #expect(await waitUntil(3) { target.lines.filter { $0 == "web click" }.count > clicks })
    // Give the focus back before the next test looks at which app is in front.
    front?.activate()
    _ = await waitUntil(3) { NSWorkspace.shared.frontmostApplication?.processIdentifier == front?.processIdentifier }
  }

  @Test func backgroundInputReachesOnlyThatWindow() async throws {
    let frontBefore = NSWorkspace.shared.frontmostApplication?.processIdentifier
    let target = try Target()
    let window = try #require(await target.window())
    let geometry = CaptureGeometry(
      x: window.frame.minX, y: window.frame.minY, width: window.frame.width, height: window.frame.height,
      displayID: CGMainDisplayID(), processID: window.processID, windowID: window.id)
    let injector = WindowInjector()

    injector.inject(.pointerButton(.left, down: true, x: 0.5, y: 0.5, clicks: 1), into: geometry)
    injector.inject(.pointerButton(.left, down: false, x: 0.5, y: 0.5, clicks: 1), into: geometry)
    injector.inject(.key(usage: 0x04, down: true, modifiers: []), into: geometry)
    injector.inject(.key(usage: 0x04, down: false, modifiers: []), into: geometry)
    injector.inject(.text("hi"), into: geometry)
    injector.inject(.scroll(dx: 0, dy: -5, continuous: true), into: geometry)

    #expect(await waitUntil(5) { target.lines.contains { $0.hasPrefix("key hi") } })
    let lines = target.lines
    // Each event arrives once, where it was aimed: the middle of the content view.
    let downs = lines.filter { $0.hasPrefix("down") }
    #expect(downs.count == 1)
    if let down = downs.first?.split(separator: " "), down.count >= 3, let x = Double(down[1]), let y = Double(down[2]) {
      #expect(abs(x - window.frame.width / 2) < 20)
      #expect(abs(y - window.frame.height / 2) < 30)
    }
    #expect(lines.filter { $0 == "up" }.count == 1)
    // The A key position, whatever the layout ("a", or "ф" with a Russian one).
    #expect(lines.filter { $0.hasPrefix("key ") && $0 != "key hi" }.count == 1)
    #expect(lines.contains { $0.hasPrefix("scroll") })
    // The user's frontmost app stays frontmost; the target never activates.
    #expect(!lines.contains("activated"))
    #expect(NSWorkspace.shared.frontmostApplication?.processIdentifier == frontBefore)
    print("target log:", lines)
  }

  @Test func capturesWindowInPlace() async throws {
    let target = try Target()
    let window = try #require(await target.window())
    let source = WindowCaptureSource(window: window, placement: .inPlace)
    let frames = FrameCounter()
    try await source.start(CaptureSettings(fps: 30, maxDimension: 4096)) { frames.add($0) }
    #expect(await waitUntil(5) { frames.count >= 5 })
    let size = try #require(frames.last)
    // Retina: the capture has about twice the window's points.
    #expect(abs(Double(size.width) - window.frame.width * 2) < 40)
    #expect(source.geometry?.processID == window.processID)
    await source.stop()
  }

  @Test func viewerControlsSharedWindowEndToEnd() async throws {
    let target = try Target()
    let window = try #require(await target.window())
    let host = RemoteHost(
      configuration: .init(deviceName: "Test Mac", fingerprint: "loopback-host", fps: 30),
      trust: MemoryTrustStore(["loopback-viewer": "Test iPad"]), injector: MacInputInjector(),
      makeSource: { WindowCaptureSource(window: window, placement: .inPlace) })
    let (hostSide, viewerSide) = LoopbackTransport.pair()
    let viewer = RemoteViewer(deviceName: "Test iPad", connection: viewerSide, trust: MemoryTrustStore())
    let frames = FrameCounter()
    viewer.onFrame = { frames.add($0) }
    host.accept(hostSide)
    viewer.start()
    #expect(await waitUntil(10) { frames.count >= 3 })
    viewer.send(.pointerButton(.left, down: true, x: 0.25, y: 0.5, clicks: 1))
    viewer.send(.pointerButton(.left, down: false, x: 0.25, y: 0.5, clicks: 1))
    viewer.send(.text("ok"))
    #expect(await waitUntil(5) { target.lines.contains("key ok") })
    #expect(target.lines.contains { $0.hasPrefix("down") })
    #expect(!target.lines.contains("activated"))
    viewer.close()
  }

  /// Creates a virtual display on this Mac for a few seconds: opt-in on top of the UI tests,
  /// `REMOTE_TEST_VIRTUAL_DISPLAY=1`.
  @Test(.enabled(if: ProcessInfo.processInfo.environment["REMOTE_TEST_VIRTUAL_DISPLAY"] == "1"))
  func movesWindowToVirtualDisplayAndBack() async throws {
    let target = try Target()
    let window = try #require(await target.window())
    // Minimized first: sharing brings it back, and it's minimized again afterwards.
    let mover = try #require(WindowMover(processID: window.processID, windowID: window.id))
    mover.isMinimized = true
    #expect(await waitUntil(3) { mover.isMinimized })
    let source = WindowCaptureSource(window: window, placement: .virtualDisplay)
    let frames = FrameCounter()
    let frontBefore = NSWorkspace.shared.frontmostApplication?.processIdentifier
    try await source.start(CaptureSettings(fps: 30, maxDimension: 2560)) { frames.add($0) }
    // Un-minimizing activates the app for a moment; the user's app gets focus back.
    #expect(NSWorkspace.shared.frontmostApplication?.processIdentifier == frontBefore)
    #expect(await waitUntil(5) { frames.count >= 5 })
    let geometry = try #require(source.geometry)
    let moved = try #require(HostWindows.list().first { $0.id == window.id })
    #expect(abs(moved.frame.minX - geometry.x) < 2, "the window sits on the virtual display")
    if let path = ProcessInfo.processInfo.environment["REMOTE_TEST_DUMP"], let frame = frames.last {
      writePNG(frame.image as! CVPixelBuffer, to: URL(fileURLWithPath: path))
    }
    #expect(moved.isOnScreen)
    // Input still reaches it there.
    let injector = WindowInjector()
    injector.inject(.pointerButton(.left, down: true, x: 0.5, y: 0.5, clicks: 1), into: geometry)
    injector.inject(.pointerButton(.left, down: false, x: 0.5, y: 0.5, clicks: 1), into: geometry)
    #expect(await waitUntil(3) { target.lines.contains { $0.hasPrefix("down") } })
    await source.stop()
    #expect(await waitUntil(3) { mover.isMinimized }, "minimized again")
    mover.isMinimized = false
    try await Task.sleep(for: .milliseconds(500))
    let back = try #require(HostWindows.list().first { $0.id == window.id })
    #expect(abs(back.frame.minX - window.frame.minX) < 2, "and back where it was")
  }
}

/// Saves a captured frame for a look (`REMOTE_TEST_DUMP=<path.png>`).
func writePNG(_ buffer: CVPixelBuffer, to url: URL) {
  let image = CIImage(cvPixelBuffer: buffer)
  let context = CIContext()
  try? context.writePNGRepresentation(of: image, to: url, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
}

final class FrameCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var frames: [VideoFrame] = []
  func add(_ f: VideoFrame) { lock.withLock { frames.append(f) } }
  var count: Int { lock.withLock { frames.count } }
  var last: VideoFrame? { lock.withLock { frames.last } }
}
#endif
