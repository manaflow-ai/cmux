import AppKit
import CmuxNextActions
import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextDesign
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Testing

/// Leo, 2026-11-28, on the relaunch after Restart to Update: "first frame is good, second frame ruins it, then the
/// settled frame is the same as the first frame so you shouldnt have torn down during second frame." The relaunch-shift
/// bench (2026-11-29) showed the chat pane laid out twice: the first frame drew the restored chat's last frame under a
/// full-width strip with no pane toolbar, 40 pt lower than the chat draws; 200-400 ms later the chat's view was made
/// (`agent_pane.view_created`), its tools took the tab row, the strip narrowed and the content grew under it. The frame
/// now lays the row out with the chat's kept tools width (`LaunchImageTabRowStandIn`), so the strip, the
/// toolbar and the content area are where the chat's view puts them, before it exists.
@MainActor @Suite(.serialized, .closesItsWindows) struct LaunchImageKeepsChatPaneChromeTests {
    /// A chat view whose header tools take the row at the kept width from its first layout, as `AgentPaneView` does
    /// with a width kept from an earlier launch (`AgentPaneTabRow.sharedWidth` while awaiting the page's report).
    final class KeptRowChat: NSView, PaneTabRowSharing {
        let width: CGFloat
        var onTabRowToolsChange: (() -> Void)?
        init(width: CGFloat) {
            self.width = width
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        var tabRowToolsWidth: CGFloat? { width }
        var tabRowToolsNeed: CGFloat? { width }
        func setTabRow(height: CGFloat, trailingInset: CGFloat) {}
        var tabRowTakesLoneTab: Bool { true }
    }

    struct Chrome: Equatable {
        let strip: NSRect
        let toolbar: NSRect?
        let toolbarHidden: Bool?
        let content: NSRect
    }

    private static func chrome(_ pane: PaneContentView) -> Chrome {
        Chrome(strip: pane.stripView.frame, toolbar: pane.toolbar?.view.frame, toolbarHidden: pane.toolbar?.view.isHidden,
               content: pane.contentHost.frame)
    }

    private static func settle(_ pane: PaneContentView) {
        for _ in 0..<4 {
            pane.needsLayout = true
            pane.layoutSubtreeIfNeeded()
        }
    }

    private static func frame(_ size: NSSize) -> NSImage {
        NSImage(size: size, flipped: false) { rect in
            NSColor.textBackgroundColor.setFill()
            rect.fill()
            return true
        }
    }

    final class Harness {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled],
                              backing: .buffered, defer: false)
        let pane: PaneContentView

        init() {
            window.isReleasedWhenClosed = false
            let items = (0..<3).map { TabItem(id: TabID("t\($0)"), title: "Tab \($0)") }
            pane = PaneContentView(stripModel: TabStripModel(tabs: items), reveal: LaunchReveal(deadline: .zero))
            let registry = ActionRegistry.standard()
            let toolbar = PaneToolbar(registry: { registry })
            toolbar.update(target: "t0", kind: nil, paneKinds: [])
            pane.toolbar = toolbar
            pane.frame = window.contentLayoutRect
            window.contentView = pane
            window.orderFrontRegardless()
            LaunchImageKeepsChatPaneChromeTests.settle(pane)
        }

        func tearDown() {
            pane.clearLaunchImage()
            window.orderOut(nil)
            window.close()
        }
    }

    private func legacyWebTabRow() -> () -> Void {
        let store = TunableStore.shared
        store.activate(file: nil)
        store.register(DesignTunables.all)
        let key = ChromeTunables.nativeRowTools.key
        let previous = store.override(key)
        store.set(key, .bool(false))
        return { store.set(key, previous) }
    }

    @Test func theChatsViewArrivingMovesNoChromeUnderItsLastFrame() throws {
        let restore = legacyWebTabRow()
        defer { restore() }
        let h = Harness()
        defer { h.tearDown() }
        let full = h.pane.bounds.size
        try #require(h.pane.contentHost.frame.height < full.height, "the test pane has no tab strip to share")
        // The relaunch's first frame: the chat's last frame (its own view at quit, sharing the row: the pane's whole
        // size, a point short as on the fleet), no chat view yet.
        h.pane.showLaunchImage(Self.frame(NSSize(width: full.width, height: full.height - 1)))
        h.pane.launchImageMayClear = { false }
        Self.settle(h.pane)
        let first = Self.chrome(h.pane)
        #expect(first.content.size == full, "the first frame laid the chat's last frame below the strip, not under it")
        #expect(first.strip.width < full.width, "the first frame kept the strip full width: the chat's tools take its end")
        // The chat's view is made after the first frame and takes the row at its kept width.
        let width = AgentPaneTabRow.launchNeed() * max(0.25, DesignSettings.shared.uiScale)
        let shown = try #require(h.pane.launchImageView)
        _ = h.pane.show(KeptRowChat(width: width))
        Self.settle(h.pane)
        #expect(Self.chrome(h.pane) == first, "the chat's view moved the pane's strip, toolbar or content: \(first) -> \(Self.chrome(h.pane))")
        #expect(h.pane.launchImageView === shown, "the chat's view arriving dropped its last frame")
    }

    @Test func defaultNativeToolsLaunchImageStaysBelowTheStrip() {
        let store = TunableStore.shared
        store.activate(file: nil)
        store.register(DesignTunables.all)
        let key = ChromeTunables.nativeRowTools.key
        let previous = store.override(key)
        store.set(key, nil)
        defer { store.set(key, previous) }
        let previousStyle = DesignSettings.shared.chromeStyle
        DesignSettings.shared.chromeStyle = .flat
        defer { DesignSettings.shared.chromeStyle = previousStyle }

        let h = Harness()
        defer { h.tearDown() }
        let before = Self.chrome(h.pane)
        h.pane.showLaunchImage(Self.frame(h.pane.bounds.size))
        h.pane.launchImageMayClear = { false }
        Self.settle(h.pane)
        #expect(Self.chrome(h.pane) == before, "with native Swift tab-bar tools enabled, the launch image stays cleanly below the tab strip")
    }

    /// A frame that is not of the pane's whole size (taken below the strip, or another layout) does not stand in for
    /// the row: the pane lays out as before.
    @Test func aFrameOfAnotherSizeLeavesTheRowToTheStrip() {
        let h = Harness()
        defer { h.tearDown() }
        let before = Self.chrome(h.pane)
        h.pane.showLaunchImage(Self.frame(h.pane.contentHost.frame.size))
        h.pane.launchImageMayClear = { false }
        Self.settle(h.pane)
        #expect(Self.chrome(h.pane) == before)
    }
}
