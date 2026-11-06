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

    let bundleID: String

    init(_ mode: [String] = [], bundleID: String = "dev.v57.remote.test-target") throws {
      self.bundleID = bundleID
      // The executable is built next to the test bundle; find it from the package root.
      let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
      // Next to the test bundle first (a build with --scratch-path), then the package's own build folders.
      let beside = Bundle(for: Target.self).bundleURL.deletingLastPathComponent()
      let candidates = [beside.appendingPathComponent("RemoteTestTarget")]
        + [".build/out/Products/Debug", ".build/debug"].map {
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
        "CFBundleExecutable": "RemoteTestTarget", "CFBundleIdentifier": bundleID,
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
      NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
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
      if process.isRunning { process.terminate() }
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

  /// Modifier keys held around a click (remote-cli's `click x y option`) reach the app with it: in a raw click's
  /// flags (a view that takes the first mouse), and in the app's current event when a background app's button is
  /// pressed through Accessibility, which is where SwiftUI and ComponentKit read an ⌥-click. A click after the keys
  /// are up has none.
  @Test(arguments: [[], ["button"]])
  func modifierKeysReachClicks(mode: [String]) async throws {
    let front = NSWorkspace.shared.frontmostApplication
    let target = try Target(mode)
    let window = try #require(await target.window())
    #expect(await waitUntil { target.lines.contains { $0.hasPrefix("ready") } })
    // A target that activated itself at launch (macOS 27 does, despite open -g) gives the focus back, so its
    // button is in an app that isn't active, as the user's other apps are.
    if let pid = target.pid, NSRunningApplication(processIdentifier: pid)?.isActive == true {
      front?.activate()
      _ = await waitUntil(3) { NSRunningApplication(processIdentifier: pid)?.isActive == false }
    }
    let activations = target.lines.filter { $0 == "activated" }.count
    let geometry = CaptureGeometry(
      x: window.frame.minX, y: window.frame.minY, width: window.frame.width, height: window.frame.height,
      displayID: CGMainDisplayID(), processID: window.processID, windowID: window.id)
    let injector = WindowInjector()
    let prefix = mode.isEmpty ? "down" : "button"
    func click(holding modifiers: [(KeyModifiers, UInt16)]) async {
      var flags: KeyModifiers = []
      for (flag, usage) in modifiers {
        flags.insert(flag)
        injector.inject(.key(usage: usage, down: true, modifiers: flags), into: geometry)
        try? await Task.sleep(for: .milliseconds(10))
      }
      injector.inject(.pointerMove(x: 0.5, y: 0.5), into: geometry)
      try? await Task.sleep(for: .milliseconds(20))
      injector.inject(.pointerButton(.left, down: true, x: 0.5, y: 0.5, clicks: 1), into: geometry)
      try? await Task.sleep(for: .milliseconds(30))
      injector.inject(.pointerButton(.left, down: false, x: 0.5, y: 0.5, clicks: 1), into: geometry)
      for (flag, usage) in modifiers.reversed() {
        try? await Task.sleep(for: .milliseconds(10))
        flags.remove(flag)
        injector.inject(.key(usage: usage, down: false, modifiers: flags), into: geometry)
      }
    }
    func presses() -> [String] { target.lines.filter { $0.hasPrefix(prefix + " ") } }

    await click(holding: [(.option, 0xE2)])
    #expect(await waitUntil(3) { presses().count == 1 })
    await click(holding: [(.command, 0xE3), (.shift, 0xE1)])
    #expect(await waitUntil(3) { presses().count == 2 })
    await click(holding: [])
    #expect(await waitUntil(3) { presses().count == 3 })
    let lines = presses()
    print("target log:", target.lines)
    #expect(lines.count == 3)
    if lines.count == 3 {
      #expect(lines[0].hasSuffix("mods=option"))
      #expect(lines[1].hasSuffix("mods=cmd,shift"))
      #expect(lines[2].hasSuffix("mods="))
    }
    #expect(target.lines.filter { $0 == "activated" }.count == activations)
    #expect(NSWorkspace.shared.frontmostApplication?.processIdentifier == front?.processIdentifier)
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
      configuration: .init(deviceName: "Test Mac", fps: 30),
      trust: MemoryTrustStore(["loopback-viewer": "Test iPad"]), injector: MacInputInjector(),
      makeSource: { WindowCaptureSource(window: window, placement: .inPlace) })
    let (hostSide, viewerSide) = LoopbackTransport.pair()
    let viewer = RemoteViewer(deviceName: "Test iPad", connection: viewerSide, trust: knownHost())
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

  /// A shared window covered by other windows (another copy of the same app, as a test copy launched with `open -g`
  /// sits behind the user's own, and another app) still shows only itself, in shots and in the stream, whichever
  /// way it's shared in place.
  @Test(arguments: [WindowCaptureSource.Placement.inPlaceWithMenus, .inPlace])
  func coveredWindowShowsItself(placement: WindowCaptureSource.Placement) async throws {
    // Each window on screen before the next opens: all three open at the same place, the covers in front.
    let ready = { (t: Target) in t.lines.contains { $0.hasPrefix("ready") } }
    let target = try Target(["color", "2050E0"])
    let window = try #require(await target.window())
    #expect(await waitUntil(5) { ready(target) })
    let sameApp = try Target(["color", "E03020"])
    let sameWindow = try #require(await sameApp.window())
    #expect(await waitUntil(5) { ready(sameApp) })
    let otherApp = try Target(["color", "20C040"], bundleID: "dev.v57.remote.test-cover")
    let otherWindow = try #require(await otherApp.window())
    #expect(await waitUntil(5) { ready(otherApp) })
    let covered = {
      let order = HostWindows.frontToBack()
      let index = { (id: CGWindowID) in order.firstIndex(of: id) ?? .max }
      return index(sameWindow.id) < index(window.id) && index(otherWindow.id) < index(window.id)
    }
    #expect(await waitUntil(3) { covered() }, "both covers are in front of the target")
    #expect(sameWindow.frame.intersects(window.frame) && otherWindow.frame.intersects(window.frame))

    let source = WindowCaptureSource(window: window, placement: placement)
    let frames = FrameCounter()
    try await source.start(CaptureSettings(fps: 30, maxDimension: 4096)) { frames.add($0) }
    defer { Task { await source.stop() } }
    // The stream.
    #expect(await waitUntil(5) { frames.count >= 3 })
    let frame = try #require(frames.last)
    let streamed = centreColour(frame.image as! CVPixelBuffer)
    #expect(isBlue(streamed), "the stream shows \(streamed)")
    // A shot (the agent tools' exact frames).
    let inspection = try #require(source.inspection())
    let shot = ColourBox()
    try await inspection.start(fps: 30, audio: false, onFrame: { shot.set(centre(of: $0)) }, onAudio: { _ in })
    #expect(await waitUntil(5) { shot.value != nil })
    await inspection.stop()
    let shotColour = try #require(shot.value)
    #expect(isBlue(shotColour), "the shot shows \(shotColour)")
    if let path = ProcessInfo.processInfo.environment["REMOTE_TEST_DUMP"] {
      writePNG(frame.image as! CVPixelBuffer, to: URL(fileURLWithPath: path))
    }
  }

  /// Shared with its menus, a window shows its process's windows that open over it later (a menu, a popover): in
  /// the stream, in a capture already running and in the next shot.
  @Test func menusPlacementFollowsTheProcessWindows() async throws {
    let target = try Target(["color", "2050E0", "popup", "2.5"])
    let window = try #require(await target.window())
    let source = WindowCaptureSource(window: window, placement: .inPlaceWithMenus)
    let frames = FrameCounter()
    try await source.start(CaptureSettings(fps: 30, maxDimension: 4096)) { frames.add($0) }
    defer { Task { await source.stop() } }
    #expect(await waitUntil(5) { frames.count >= 3 })
    #expect(isBlue(centreColour(try #require(frames.last).image as! CVPixelBuffer)))
    // A capture running when the popup opens.
    let running = try #require(source.inspection())
    let seen = ColourBox()
    try await running.start(fps: 30, audio: false, onFrame: { seen.set(centre(of: $0)) }, onAudio: { _ in })
    #expect(await waitUntil(1) { seen.value.map(isBlue) == true })
    #expect(await waitUntil(5) { target.lines.contains("popup") })
    #expect(await waitUntil(2) { seen.latest.map(isYellow) == true }, "the capture shows \(String(describing: seen.latest))")
    await running.stop()
    // The stream.
    #expect(
      await waitUntil(2) { frames.last.map { isYellow(centreColour($0.image as! CVPixelBuffer)) } == true },
      "the stream shows the popup")
    // A shot afterwards.
    let shot = try #require(source.inspection())
    let shotColour = ColourBox()
    try await shot.start(fps: 30, audio: false, onFrame: { shotColour.set(centre(of: $0)) }, onAudio: { _ in })
    #expect(await waitUntil(5) { shotColour.value != nil })
    await shot.stop()
    #expect(shotColour.value.map(isYellow) == true, "the shot shows \(String(describing: shotColour.value))")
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

/// The colour at the middle of a frame (NV12 or BGRA), 0...1 sRGB.
func centreColour(_ buffer: CVPixelBuffer) -> (Double, Double, Double) {
  let image = CIImage(cvPixelBuffer: buffer)
  let centre = CGRect(x: image.extent.midX, y: image.extent.midY, width: 1, height: 1)
  var pixel = [UInt8](repeating: 0, count: 4)
  CIContext().render(
    image, toBitmap: &pixel, rowBytes: 4, bounds: centre, format: .RGBA8,
    colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
  return (Double(pixel[0]) / 255, Double(pixel[1]) / 255, Double(pixel[2]) / 255)
}

/// The colour at the middle of an inspection frame (BGRA), 0...1 sRGB.
func centre(of frame: PixelFrame) -> (Double, Double, Double) {
  let pixel = (frame.base + (frame.height / 2) * frame.bytesPerRow + (frame.width / 2) * 4)
    .assumingMemoryBound(to: UInt8.self)
  return (Double(pixel[2]) / 255, Double(pixel[1]) / 255, Double(pixel[0]) / 255)
}

/// RemoteTestTarget's `color 2050E0`, give or take the encoding.
func isBlue(_ c: (Double, Double, Double)) -> Bool { c.2 > 0.6 && c.0 < 0.35 && c.1 < 0.5 }
/// Its popup.
func isYellow(_ c: (Double, Double, Double)) -> Bool { c.0 > 0.8 && c.1 > 0.7 && c.2 < 0.35 }

/// The first colour seen and the latest.
final class ColourBox: @unchecked Sendable {
  private let lock = NSLock()
  private var first: (Double, Double, Double)?
  private var last: (Double, Double, Double)?
  func set(_ c: (Double, Double, Double)) {
    lock.withLock {
      if first == nil { first = c }
      last = c
    }
  }
  var value: (Double, Double, Double)? { lock.withLock { first } }
  var latest: (Double, Double, Double)? { lock.withLock { last } }
}

/// Counts frames and keeps the latest only: ScreenCaptureKit stops delivering once its few buffers are all held.
final class FrameCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var frames = 0
  private var latest: VideoFrame?
  func add(_ f: VideoFrame) {
    lock.withLock {
      frames += 1
      latest = f
    }
  }
  var count: Int { lock.withLock { frames } }
  var last: VideoFrame? { lock.withLock { latest } }
}
#endif
