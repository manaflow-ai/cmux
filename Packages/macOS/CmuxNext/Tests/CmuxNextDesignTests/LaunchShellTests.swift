import AppKit
@testable import CmuxNextDesign
import CmuxNextTestSupport
import Testing

/// The stage-0 launch window (cmuxterm-hq docs/design/launch-shell-first.md): what it holds for
/// the real window, in what order, and how a held event is rebuilt for it. The policy itself is
/// Rust's (cmux-launch-shell); these check the wiring.
@MainActor
@Suite(.closesItsWindows)
struct LaunchShellTests {
    private func key(_ characters: String, _ type: NSEvent.EventType = .keyDown, window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0,
                                      windowNumber: window.windowNumber, context: nil, characters: characters,
                                      charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 0))
    }

    @Test func typedKeysAreHeldInArrivalOrderAndHoverPasses() throws {
        let window = LaunchShellWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 400), title: "stage 0")
        defer { window.close() }
        for c in ["l", "s", "\r"] { window.sendEvent(try key(c, window: window)) }
        window.sendEvent(try key("s", .keyUp, window: window))
        let hover = try #require(NSEvent.mouseEvent(with: .mouseMoved, location: .zero, modifierFlags: [], timestamp: 0,
                                                    windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                    clickCount: 0, pressure: 0))
        window.sendEvent(hover)
        let held = window.takeHeld()
        #expect(held.map(\.type) == [.keyDown, .keyDown, .keyDown, .keyUp])
        #expect(held.compactMap(\.characters) == ["l", "s", "\r", "s"])
        #expect(window.takeHeld().isEmpty)
    }

    @Test func theBareLaunchsContentTakesItsOwnKeys() throws {
        let window = LaunchShellWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 400), title: "stage 0")
        defer { window.close() }
        window.holdsInput = false
        window.sendEvent(try key("x", window: window))
        #expect(window.takeHeld().isEmpty)
    }

    @Test func aHeldEventIsRebuiltForTheRealWindow() throws {
        let stage0 = LaunchShellWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 400), title: "stage 0")
        let real = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled],
                            backing: .buffered, defer: false)
        // A window closed by hand must not release itself too: `close()` would free it, then ARC's release
        // over-frees it in the autorelease pool (signal 11, cmux-next swift test shard 6, run 49412285673).
        real.isReleasedWhenClosed = false
        defer { stage0.close(); real.close() }
        let moved = try #require(LaunchShellReplay.event(try key("é", window: stage0), to: real))
        #expect(moved.windowNumber == real.windowNumber)
        #expect(moved.characters == "é" && moved.type == .keyDown)
        let click = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: CGPoint(x: 40, y: 30), modifierFlags: [],
                                                    timestamp: 0, windowNumber: stage0.windowNumber, context: nil,
                                                    eventNumber: 1, clickCount: 1, pressure: 1))
        let movedClick = try #require(LaunchShellReplay.event(click, to: real))
        #expect(movedClick.windowNumber == real.windowNumber && movedClick.locationInWindow == CGPoint(x: 40, y: 30))
    }

    /// A swap that does not order the real window front still moves key off stage 0 (app 4236d7e5:
    /// the closed stage 0 stayed the key window), unless another window took key meanwhile.
    @Test func aPlainSwapHandsStage0sKeyToTheRealWindow() {
        let stage0 = LaunchShellWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 400), title: "stage 0")
        let other = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled],
                             backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false
        defer { stage0.close(); other.close() }
        #expect(LaunchShell.handsKey(from: stage0, keyWindow: stage0))
        #expect(LaunchShell.handsKey(from: stage0, keyWindow: nil))
        #expect(!LaunchShell.handsKey(from: stage0, keyWindow: other))
    }

    @Test func eventKindsMatchTheRustInputKinds() {
        #expect(LaunchShellReplay.kind(.keyDown) == 1 && LaunchShellReplay.kind(.keyUp) == 2)
        #expect(LaunchShellReplay.kind(.flagsChanged) == 3)
        #expect(LaunchShellReplay.kind(.rightMouseDown) == 4 && LaunchShellReplay.kind(.otherMouseUp) == 5)
        #expect(LaunchShellReplay.kind(.leftMouseDragged) == 6 && LaunchShellReplay.kind(.scrollWheel) == 7)
        #expect(LaunchShellReplay.kind(.mouseMoved) == 8 && LaunchShellReplay.kind(.appKitDefined) == 0)
    }

    /// A fresh home (no launch record, no layout cache) knows no theme: stage 0 makes no window rather
    /// than paint a guessed colour that flashes to the real theme (startup video at e77af242).
    @Test func noSavedLookMakesNoWindow() throws {
        let support = FileManager.default.temporaryDirectory.appending(path: "launch-shell-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: support) }
        let marks = LaunchShellMarks()
        let shell = LaunchShell.prepare(support: support, build: "test+0", mark: { marks.append($0) })
        shell.show(title: "stage 0")
        #expect(shell.window == nil)
        #expect(marks.all.contains("launch_shell.none_unknown_look"))
    }

    @Test func theBuildKeyKeepsOnlyKeyCharacters() {
        #expect(LaunchShellPaths.build(info: ["CFBundleVersion": "4294", "CMUXCommit": "abc123"]) == "4294+abc123")
        #expect(LaunchShellPaths.build(info: ["CFBundleVersion": "1/../2 x"]) == "1..2x")
        #expect(LaunchShellPaths.build(info: [:]) == "unknown")
    }

    /// Writes a layout cache with one themed window at `frame` on `screen`, as the app's last run leaves it.
    private static func saveLayoutCache(in support: URL, window frame: CGRect, on screen: NSScreen) throws {
        let displayID = LayoutCacheDisplay.id(of: screen)
        let cache = LayoutCacheDocument(
            buildKey: "old-build+1",
            displays: [LayoutCacheDisplay(id: displayID, frame: LayoutCacheRect(screen.frame), backingScale: screen.backingScaleFactor)],
            windows: [LayoutCacheWindow(
                id: "w-1",
                frame: LayoutCacheRect(frame),
                displayId: displayID,
                backingScale: screen.backingScaleFactor,
                fullscreen: false,
                alpha: 1,
                appearance: .dark,
                theme: LayoutCacheTheme(backgroundRgba: [20, 20, 20, 255], barRgba: [20, 20, 20, 255]),
                sidebar: LayoutCacheSidebar(width: 240, collapsed: false),
                workspaceId: "ws-1",
                tabId: "",
                tabStrip: [],
                panes: nil
            )]
        )
        let cachePath = try #require(LayoutCacheFFI.path(support: support))
        let cacheURL = URL(fileURLWithPath: cachePath)
        try FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(try #require(LayoutCacheFFI.json(cache)).utf8).write(to: cacheURL)
    }

    /// Even when stage 0 does not open a window (`showsWindow: false`), `LaunchShell.prepare` still
    /// loads `layout-cache/v1.json` and exposes `launchFrame`, and `willPresent` applies that exact
    /// frame before the real window is ordered on screen.
    @Test func preparedLayoutCachePinsWindowFrameBeforeOrderingOnScreen() throws {
        guard let screen = NSScreen.screens.first else { return }
        let support = FileManager.default.temporaryDirectory.appending(path: "launch-shell-frame-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: support) }
        let visible = screen.visibleFrame
        let saved = CGRect(
            x: (visible.minX + 44).rounded(),
            y: (visible.minY + 38).rounded(),
            width: min(940, visible.width - 88).rounded(),
            height: min(610, visible.height - 76).rounded()
        )
        try Self.saveLayoutCache(in: support, window: saved, on: screen)
        // An earlier run's state: without it the plan is a first launch ever, which restores no frame.
        try Data("{}\n".utf8).write(to: support.appending(path: "launch-times.jsonl"))

        let marks = LaunchShellMarks()
        // New build key ("new-build+2" != "old-build+1"), simulating a nightly update with no stage 0 window.
        let shell = LaunchShell.prepare(support: support, build: "new-build+2", showsWindow: false, mark: { marks.append($0) })
        shell.show(title: "stage 0")
        #expect(shell.window == nil)
        #expect(shell.layoutCache != nil)
        #expect(shell.launchFrame?.integral == saved.integral)

        let real = NSWindow(
            contentRect: CGRect(x: visible.minX, y: visible.minY, width: 600, height: 400),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        real.isReleasedWhenClosed = false
        defer { real.close() }
        #expect(!real.isVisible)
        #expect(!shell.willPresent(real))
        #expect(!real.isVisible, "willPresent sets the saved frame before the window opens")
        #expect(real.frame.integral == saved.integral)
    }

    @Test func fullscreenCachedWindowDoesNotPinFullscreenBounds() throws {
        guard let screen = NSScreen.screens.first else { return }
        let support = FileManager.default.temporaryDirectory.appending(path: "launch-shell-fs-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: support) }
        let displayID = LayoutCacheDisplay.id(of: screen)
        let cache = LayoutCacheDocument(
            buildKey: "build+1",
            displays: [LayoutCacheDisplay(id: displayID, frame: LayoutCacheRect(screen.frame), backingScale: screen.backingScaleFactor)],
            windows: [LayoutCacheWindow(
                id: "w-fs",
                frame: LayoutCacheRect(screen.frame),
                displayId: displayID,
                backingScale: screen.backingScaleFactor,
                fullscreen: true,
                alpha: 1,
                appearance: .dark,
                theme: LayoutCacheTheme(backgroundRgba: [20, 20, 20, 255], barRgba: [20, 20, 20, 255]),
                sidebar: LayoutCacheSidebar(width: 240, collapsed: false),
                workspaceId: "ws-1",
                tabId: "",
                tabStrip: [],
                panes: nil
            )]
        )
        let cachePath = try #require(LayoutCacheFFI.path(support: support))
        let cacheURL = URL(fileURLWithPath: cachePath)
        try FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(try #require(LayoutCacheFFI.json(cache)).utf8).write(to: cacheURL)
        let shell = LaunchShell.prepare(support: support, build: "build+2", showsWindow: false, mark: { _ in })
        #expect(shell.layoutCache?.restoredFrame(for: "w-fs") == nil)
        #expect(shell.launchFrame == nil)
    }

    /// When stage 0 is already dismissed or swapped before a content wait expires, its timers are
    /// cancelled and no stale swap runs afterwards.
    /// Stage 0 opens only with a saved look (``noSavedLookMakesNoWindow()``), so the last run's layout cache is there.
    @Test func dismissCancelsPendingTimersCleanly() async throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.screens.first else { return }
        let marks = LaunchShellMarks()
        let support = FileManager.default.temporaryDirectory.appending(path: "launch-shell-dismiss-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: support) }
        try Self.saveLayoutCache(in: support, window: screen.visibleFrame.insetBy(dx: 40, dy: 40).integral, on: screen)
        let shell = LaunchShell.prepare(support: support, build: "build+1", showsWindow: true, mark: { marks.append($0) })
        shell.content.bare = { frame, _ in NSView(frame: frame) }
        shell.content.bareReady = { _ in }
        shell.show(title: "cmux")
        #expect(shell.window != nil)
        let real = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        real.isReleasedWhenClosed = false
        defer { real.orderOut(nil); real.close() }
        shell.presented(real)
        shell.dismiss(swappedTo: real)
        #expect(shell.window == nil)
        #expect(marks.all.contains { $0.hasPrefix("launch_shell.swapped") })
    }
    /// Stage 0 hands its decoded launch image to its window view and drops `LaunchShellPrepared`'s copy,
    /// and `dismiss` clears the stage-0 window's contentView so the full-window Retina CGImage is freed.
    @Test func stageZeroShowAndDismissReleasesDecodedLaunchImage() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appending(path: "launch-shell-img-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let context = try #require(CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        let cgImage = try #require(context.makeImage())
        let png = try #require(NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:]))
        let url = folder.appending(path: "frame.png")
        try png.write(to: url)

        let marks = LaunchShellMarks()
        let prepared = LaunchShellPrepared(frame: CGRect(x: 100, y: 100, width: 640, height: 400),
                                           look: LaunchShellLook(background: .black, bar: .black, dark: true), imagePath: url.path)
        prepared.decode(url.path, mark: { marks.append($0) })
        let deadline = ContinuousClock.now + .seconds(5)
        while prepared.isDecoding, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(prepared.image() != nil, "background decode populates the launch image")

        let shell = LaunchShell(prepared: prepared, mark: { marks.append($0) })
        shell.show(title: "cmux")
        let stage0 = try #require(shell.window)
        #expect(stage0.contentView?.layer?.contents != nil, "stage 0 draws the launch image with no blank cover")
        #expect(prepared.image() == nil, "prepared drops its duplicate CGImage once stage 0 owns it")

        shell.dismiss()
        #expect(shell.window == nil)
        #expect(stage0.contentView == nil, "dismiss clears the image view so the Retina CGImage is released")
    }

    /// If `presented` or `dismiss` releases the prepared image while background decode is still running,
    /// the late decode result is discarded rather than retained for the lifetime of `LaunchShell`.
    @Test func releaseImageDiscardsLateBackgroundDecode() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "launch-shell-late-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let context = try #require(CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let cgImage = try #require(context.makeImage())
        let png = try #require(NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:]))
        let url = folder.appending(path: "frame.png")
        try png.write(to: url)

        let prepared = LaunchShellPrepared(frame: CGRect(x: 100, y: 100, width: 640, height: 400),
                                           look: LaunchShellLook(background: .black, bar: .black, dark: true), imagePath: url.path)
        prepared.decode(url.path, mark: { _ in })
        prepared.releaseImage()
        let deadline = ContinuousClock.now + .seconds(5)
        while prepared.isDecoding, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(prepared.image() == nil, "discarded decode must not retain a CGImage")
        var delivered: CGImage?
        prepared.whenDecoded { delivered = $0 }
        #expect(delivered == nil)
    }
}

private nonisolated final class LaunchShellMarks: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func append(_ value: String) { lock.lock(); values.append(value); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return values }
}
