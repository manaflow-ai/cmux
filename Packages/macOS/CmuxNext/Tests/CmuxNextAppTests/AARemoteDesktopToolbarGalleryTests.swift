import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextRemoteView
import CmuxNextTestSupport
import CmuxTheme
import Foundation
import Testing

/// Open Desktop's top bar (`RemoteHoverToolbar` over `RemoteDesktopPaneView`): the real pane drawn offscreen over a
/// live session, in Soft Blue light and dark, with the pointer over the pane (the bar up) and idle (the bar faded).
/// Written as PNGs under `remote-desktop-toolbar-gallery/` in the package and bundled to
/// `remote-desktop-toolbar-gallery.tar` for `cmux-ci run --artifact`. Runs only with `CMUX_TEST_REQUIRE_GUI=1`.
/// Leo, 2026-11-29: "idk how to get the top bar to appear when i want it".
@MainActor @Suite(.serialized, .closesItsWindows) struct AARemoteDesktopToolbarGalleryTests {
    enum Shot: String, CaseIterable {
        /// The pointer over a live Cloud desktop: the bar is up.
        case hover
        /// A live Cloud desktop, idle: the bar faded (and whatever brings it back).
        case idle
        /// The pointer over a live desktop with the View/Control toggle.
        case toggleHover
    }

    static func render(_ shot: Shot, theme: String, dark: Bool, width: CGFloat = 900) async throws -> CGImage {
        _ = NSApplication.shared
        let height: CGFloat = 360
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: width, height: height), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let root = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        root.wantsLayer = true
        root.appearance = window.appearance
        window.contentView = root
        let input = try AANestedGroupsGalleryTests.input(theme)
        _ = ThemeScope.app.store.apply(input)
        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec(theme), input: input, animated: false)
        scope.root(root)
        root.layer?.backgroundColor = scope.perform { Palette.contentBackground.withAlphaComponent(1) }.cgColor
        let streaming = RemoteViewStatus(path: .direct, rttMs: 18, state: .streaming)
        let source = MockRemoteStreamSource(status: streaming)
        let cloud = shot != .toggleHover
        let pane = RemoteDesktopPane(hostName: cloud ? "Build box" : "studio-mac", source: source, inputSink: nil,
                                     initialMode: cloud ? .view : .control, viaCloudTunnel: cloud,
                                     modeControl: cloud ? .takeOver : .toggle)
        pane.view.frame = root.bounds
        pane.view.autoresizingMask = [.width, .height]
        root.addSubview(pane.view)
        pane.apply(.status(streaming))
        pane.apply(.frameShown)
        if shot != .idle {
            let entered = try #require(NSEvent.enterExitEvent(
                with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                eventNumber: 0, trackingNumber: 0, userData: nil))
            pane.view.mouseEntered(with: entered)
        }
        window.orderFrontRegardless()
        root.layoutSubtreeIfNeeded()
        root.layoutSubtreeIfNeeded()
        // The bar's fade runs as an animation: settle it before the capture.
        try? await Task.sleep(for: .milliseconds(400))
        for view in AANestedGroupsGalleryTests.all(root) { view.needsDisplay = true; view.displayIfNeeded() }
        CATransaction.flush()
        var image: CGImage?
        for _ in 0..<20 where image == nil {
            CATransaction.flush()
            try? await Task.sleep(for: .milliseconds(50))
            image = try? await window.screenshotImage()
        }
        if image == nil, let rep = root.bitmapImageRepForCachingDisplay(in: root.bounds) {
            // A fleet Mac without screen-capture access: the views drawn offscreen, as the viewer gallery captures them.
            root.cacheDisplay(in: root.bounds, to: rep)
            image = rep.cgImage
        }
        window.close()
        let captured = try #require(image)
        #expect(!captured.isFullyTransparent)
        return captured
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CMUX_TEST_REQUIRE_GUI"] == "1"))
    func renderGallery() async throws {
        let out = AANestedGroupsGalleryTests.packageRoot.appending(path: "remote-desktop-toolbar-gallery")
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        for shot in Shot.allCases {
            for (mode, theme, dark) in [("light", "Soft Blue Light", false), ("dark", "Soft Blue", true)] {
                let image = try await Self.render(shot, theme: theme, dark: dark)
                let url = out.appending(path: "toolbar-\(shot.rawValue)-\(mode).png")
                let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
                CGImageDestinationAddImage(dest, image, nil)
                #expect(CGImageDestinationFinalize(dest))
            }
        }
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.currentDirectoryURL = AANestedGroupsGalleryTests.packageRoot
        tar.arguments = ["cf", "remote-desktop-toolbar-gallery.tar", "remote-desktop-toolbar-gallery"]
        try tar.run()
        tar.waitUntilExit()
        #expect(tar.terminationStatus == 0)
    }
}
