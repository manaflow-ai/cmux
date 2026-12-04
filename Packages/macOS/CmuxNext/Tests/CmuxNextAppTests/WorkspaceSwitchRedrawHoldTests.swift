import AppKit
import CmuxNextAgentPane
import CmuxNextDesign
@testable import CmuxNextApp
import CmuxNextSidebar
import CmuxNextTabs
import CmuxNextTestSupport
import Testing

/// Leo 2026-10-20: "when I'm switching to and from workspaces, we shouldn't be having these wild-ass
/// layout shifts ... Already cached things just load immediately." A parked workspace keeps its size
/// while hidden; when the window or the sidebar changed meanwhile, its chats showed their last
/// frames at the old size on the first frame back, then jumped to the new one. The window keeps the
/// outgoing workspace until they drew at the new size; at the size it was parked at, a workspace
/// shows at once.
@MainActor @Suite(.serialized, .closesItsWindows) struct WorkspaceSwitchRedrawHoldTests {
    /// A chat's page: it drew before, and draws again at a new size when told to.
    final class DrawnPage: NSView, WorkspacePageRedrawing {
        var hasDrawnFrame = true
        private var waiting: [() -> Void] = []
        private(set) var asked = 0
        func whenRedrawn(_ body: @escaping () -> Void) {
            asked += 1
            waiting.append(body)
        }

        func redraw() {
            let callbacks = waiting
            waiting = []
            callbacks.forEach { $0() }
        }
    }

    /// An in-tree Chromium page (`AgentPaneView` with `InTreePages` active): told hidden while its workspace was
    /// parked, Chromium dropped its frame, so shown again at the same size it shows nothing until it draws one.
    final class FrameDroppingPage: NSView, WorkspacePageRedrawing {
        var hasDrawnFrame = true
        var dropsFrameWhileParked = true
        private var redrawn: [() -> Void] = []
        private var frames: [() -> Void] = []
        private(set) var askedForFrame = 0
        func whenRedrawn(_ body: @escaping () -> Void) { redrawn.append(body) }
        func revealLayoutDone() {
            let callbacks = redrawn
            redrawn = []
            callbacks.forEach { $0() } // at the size it drew at: nothing to redraw
        }
        func whenFrameShown(_ body: @escaping () -> Void) {
            askedForFrame += 1
            frames.append(body)
        }
        func drawFrame() {
            let callbacks = frames
            frames = []
            callbacks.forEach { $0() }
        }
    }

    /// A terminal's surface (`TerminalSurfaceView`, ask-c98cbfb7bb): it learns its new size from the reveal's layout,
    /// and answers after it, at once when its frame at that size already shows, else when that frame lands.
    final class LaidOutPage: NSView, WorkspacePageRedrawing {
        var hasDrawnFrame = true
        /// A size went to Ghostty with the reveal's layout and its frame has not shown yet.
        var framePending = false
        private var waiting: [() -> Void] = []
        private(set) var asked = 0
        func whenRedrawn(_ body: @escaping () -> Void) {
            asked += 1
            waiting.append(body)
        }

        func revealLayoutDone() { if !framePending { answer() } }

        func land() {
            framePending = false
            answer()
        }

        private func answer() {
            let callbacks = waiting
            waiting = []
            callbacks.forEach { $0() }
        }
    }

    static func root() -> (NSWindow, WindowRootView) {
        _ = NSApplication.shared
        let root = WindowRootView(sidebar: SidebarContainerView(model: SidebarModel()))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 640),
                              styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = root
        settle(root)
        return (window, root)
    }

    /// The window's chrome settles over its first passes (the titlebar band, the sidebar, then the
    /// main pane under them): a workspace parked before then keeps a size the pane no longer has.
    static func settle(_ root: WindowRootView) {
        for _ in 0..<4 { root.layoutSubtreeIfNeeded() }
    }

    /// A workspace whose layout is one page filling it.
    static func workspace(_ page: NSView) -> WorkspaceContentView {
        let layout = NSView()
        let view = WorkspaceContentView(layoutView: layout, bar: TabStripView(model: TabStripModel()))
        page.autoresizingMask = [.width, .height]
        layout.addSubview(page)
        return view
    }

    /// Shows `view` and lets the window lay it out, its page filling it.
    static func show(_ view: WorkspaceContentView, in root: WindowRootView) {
        root.show(view)
        settle(root)
        // The shown workspace fills the main pane, as a window's later passes leave it.
        if let host = view.superview { view.frame = host.bounds }
        view.layoutView.subviews.first?.frame = view.layoutView.bounds
    }

    @Test func aWorkspaceShownAgainAtAnotherSizeWaitsForItsPagesToRedraw() {
        let (window, root) = Self.root()
        defer { window.close() }
        let first = DrawnPage(), second = DrawnPage()
        let a = Self.workspace(first), b = Self.workspace(second)
        Self.show(a, in: root)
        Self.show(b, in: root)
        #expect(a.isHidden)
        // The window grows while A is parked.
        window.setContentSize(NSSize(width: 1240, height: 700))
        root.layoutSubtreeIfNeeded()
        root.show(a)
        #expect(first.asked == 1, "A's page is asked to draw at the new size")
        #expect(a.alphaValue == 0, "A stays out of sight until its page drew at the new size")
        #expect(!b.isHidden, "B stays on screen meanwhile: no frame of A at its old size")
        #expect(a.frame.size == b.frame.size, "A already has the size it shows at")
        first.redraw()
        #expect(a.alphaValue == 1)
        #expect(b.isHidden)
    }

    @Test func aWorkspaceShownAgainAtTheSizeItWasParkedAtShowsAtOnce() throws {
        let (window, root) = Self.root()
        defer { window.close() }
        let first = DrawnPage(), second = DrawnPage()
        let a = Self.workspace(first), b = Self.workspace(second)
        Self.show(a, in: root)
        Self.show(b, in: root)
        try #require(a.frame.size == b.frame.size, "parked at \(a.frame.size), shown at \(b.frame.size)")
        let host = try #require(a.superview)
        try #require(a.frame.size == host.bounds.size, "parked at \(a.frame), host \(host.frame) bounds \(host.bounds)")
        root.show(a)
        #expect(first.asked == 0)
        #expect(a.alphaValue == 1)
        #expect(b.isHidden)
    }

    /// 2026-12-03: "my whole screen flashes gray" on every workspace switch and New Tab, since in-tree Chromium pages
    /// went on by default. A workspace shown again at the size it was parked at showed at once, but its in-tree
    /// pages had dropped their frames while parked: the first frames back were the panes' bare ground. The window
    /// keeps the outgoing workspace until those pages drew.
    @Test func aWorkspaceWhosePagesDroppedTheirFramesWaitsForThemAtTheSameSize() throws {
        let (window, root) = Self.root()
        defer { window.close() }
        let first = FrameDroppingPage(), second = DrawnPage()
        let a = Self.workspace(first), b = Self.workspace(second)
        Self.show(a, in: root)
        Self.show(b, in: root)
        try #require(a.frame.size == b.frame.size, "parked at \(a.frame.size), shown at \(b.frame.size)")
        root.show(a)
        #expect(first.askedForFrame == 1, "A's page is asked for a frame while shown")
        #expect(a.alphaValue == 0, "A stays out of sight until its page drew: no frame of bare ground")
        #expect(!b.isHidden, "B stays on screen meanwhile")
        first.drawFrame()
        #expect(a.alphaValue == 1)
        #expect(b.isHidden)
    }

    /// A page that keeps its frame while parked (WebKit, child-window Chromium) still shows at once at the same size.
    @Test func aPageThatKeepsItsFrameWhileParkedHoldsNoSwitchAtTheSameSize() throws {
        let (window, root) = Self.root()
        defer { window.close() }
        let first = FrameDroppingPage(), second = DrawnPage()
        first.dropsFrameWhileParked = false
        let a = Self.workspace(first), b = Self.workspace(second)
        Self.show(a, in: root)
        Self.show(b, in: root)
        try #require(a.frame.size == b.frame.size)
        root.show(a)
        #expect(first.askedForFrame == 0)
        #expect(a.alphaValue == 1)
        #expect(b.isHidden)
    }

    @Test func aPageThatNeverDrewHoldsNoSwitch() {
        let (window, root) = Self.root()
        defer { window.close() }
        let first = DrawnPage(), second = DrawnPage()
        first.hasDrawnFrame = false
        let a = Self.workspace(first), b = Self.workspace(second)
        Self.show(a, in: root)
        Self.show(b, in: root)
        window.setContentSize(NSSize(width: 1240, height: 700))
        root.layoutSubtreeIfNeeded()
        root.show(a)
        // Its own loading state covers it at its final size (AgentPaneLoadingView).
        #expect(a.alphaValue == 1)
        #expect(b.isHidden)
    }

    /// Leo 2026-11-29: "i leave a tab then resize another tab and then i go back and then it re-renders instead of
    /// simply already being at hte new position". A terminal's workspace shown again at another size: the window keeps
    /// the outgoing workspace until the terminal's frame at the new size lands, and no frame shows its old one.
    @Test func aTerminalShownAgainAtAnotherSizeShowsOnceItsFrameAtThatSizeLands() {
        let (window, root) = Self.root()
        defer { window.close() }
        let terminal = LaidOutPage(), other = DrawnPage()
        terminal.framePending = true
        let a = Self.workspace(terminal), b = Self.workspace(other)
        Self.show(a, in: root)
        Self.show(b, in: root)
        window.setContentSize(NSSize(width: 1240, height: 700))
        root.layoutSubtreeIfNeeded()
        root.show(a)
        #expect(terminal.asked == 1, "A's terminal is asked to draw at the new size")
        #expect(a.alphaValue == 0, "A stays out of sight while its terminal's frame at the new size is not drawn")
        #expect(!b.isHidden, "B stays on screen meanwhile: no frame of A's terminal at its old size")
        terminal.land()
        #expect(a.alphaValue == 1)
        #expect(b.isHidden)
    }

    /// A terminal already at its size once the reveal laid it out holds nothing: the switch shows in the same turn.
    @Test func aTerminalAtItsSizeAfterTheRevealsLayoutShowsAtOnce() {
        let (window, root) = Self.root()
        defer { window.close() }
        let terminal = LaidOutPage(), other = DrawnPage()
        let a = Self.workspace(terminal), b = Self.workspace(other)
        Self.show(a, in: root)
        Self.show(b, in: root)
        window.setContentSize(NSSize(width: 1240, height: 700))
        root.layoutSubtreeIfNeeded()
        root.show(a)
        #expect(terminal.asked == 1)
        #expect(a.alphaValue == 1, "no frame to wait for: A shows in the switch's own turn")
        #expect(b.isHidden)
    }
}
