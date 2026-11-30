import AppKit
@testable import CmuxNextApp
import CmuxNextDesign
@testable import CmuxNextLayout
import CmuxNextTabs
import CmuxNextTestSupport
import Testing

/// The next Cmd-N's workspace view (`WindowController.reservedContent`) waits in the window parked at alpha 0, at the
/// content host's size (`addPrewarmedSubview`), so a Cmd-N only moves it in. Its layout root fitted its screens again in
/// every step of a window's live resize: in 841 of 841 window steps of a profiled drag (other Mac, base fc30dcdd,
/// 2026-11-29), that root's `root_fit_screens` took 1.0 ms p50 and 1.5 ms p95 beside the shown workspace's 9.7 ms, for
/// a workspace nobody sees. A root that is not live keeps its screens' size through the live resize and fits them once
/// after it, so the reserved workspace is at the window's size again before any Cmd-N can show it.
@MainActor @Suite(.serialized, .closesItsWindows) struct ReservedWorkspaceLiveResizeTests {
    /// AppKit's live resize, which a test cannot start: `inLiveResize` while `resizing` is set.
    final class Window: NSWindow {
        var resizing = false
        override var inLiveResize: Bool { resizing }
    }

    final class Panes: LayoutPaneContentProvider {
        func makeContentView(for pane: CmuxNextLayout.PaneID) -> NSView { NSView() }
    }

    struct Rig {
        let window: Window
        let host: NSView
        let shown: LayoutRootView
        let spareView: WorkspaceContentView
        let spare: LayoutRootView
        let panes: Panes
    }

    static func root(_ panes: Panes, _ name: String) -> LayoutRootView {
        let columns = (1...2).map { LayoutColumn(id: CmuxNextLayout.ColumnID("\(name)c\($0)"), width: 0.5, root: .leaf(CmuxNextLayout.PaneID("\(name)p\($0)"))) }
        let model = LayoutModel(screens: [LayoutScreen(id: CmuxNextLayout.ScreenID(name), name: name, layout: .columns(columns))], activeScreenID: CmuxNextLayout.ScreenID(name),
                                focusedPane: CmuxNextLayout.PaneID("\(name)p1"))
        let root = LayoutRootView(model: model, contentProvider: panes)
        root.context.reduceMotionOverride = true
        return root
    }

    /// A window whose content host (the app's `MainPaneCardView`, pinned to the content view's edges as `WindowRootView`
    /// pins it) holds a shown workspace and the reserved one, mounted as `reservedContent` mounts it.
    static func make() -> Rig {
        _ = NSApplication.shared
        let window = Window(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700), styleMask: [.titled, .resizable],
                            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 1100, height: 700))
        window.contentView = content
        let host = MainPaneCardView(frame: .zero)
        host.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: content.leadingAnchor), host.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            host.topAnchor.constraint(equalTo: content.topAnchor), host.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        content.layoutSubtreeIfNeeded()
        let panes = Panes()
        let shown = root(panes, "a")
        let shownView = WorkspaceContentView(layoutView: shown, bar: TabStripView(model: TabStripModel()))
        shownView.frame = host.bounds
        shownView.autoresizingMask = [.width, .height]
        host.addSubview(shownView)
        let spare = root(panes, "b")
        let spareView = WorkspaceContentView(layoutView: spare, bar: TabStripView(model: TabStripModel()))
        spareView.setParked(true)
        host.addPrewarmedSubview(spareView)
        window.orderFrontRegardless()
        content.layoutSubtreeIfNeeded()
        return Rig(window: window, host: host, shown: shown, spareView: spareView, spare: spare, panes: panes)
    }

    /// What AppKit does at a live resize's start and end: every view in the window hears it.
    static func tellEveryView(in window: NSWindow, _ hook: (NSView) -> Void) {
        func walk(_ view: NSView) {
            hook(view)
            view.subviews.forEach(walk)
        }
        window.contentView.map(walk)
    }

    /// A drag of the window's right edge, 8 pt a step, in and out: each step sets the window's frame and lays it out,
    /// as AppKit's live resize does in its tracking loop.
    static func drag(_ rig: Rig, step: (Int) -> Void = { _ in }) {
        rig.window.resizing = true
        tellEveryView(in: rig.window) { $0.viewWillStartLiveResize() }
        let widths = Array(stride(from: 1092, through: 700, by: -8)) + Array(stride(from: 708, through: 1100, by: 8))
        for (index, width) in widths.enumerated() {
            rig.window.setContentSize(NSSize(width: CGFloat(width), height: 700))
            rig.window.contentView?.layoutSubtreeIfNeeded()
            step(index)
        }
        rig.window.setContentSize(NSSize(width: 940, height: 640))
        rig.window.contentView?.layoutSubtreeIfNeeded()
        rig.window.resizing = false
        tellEveryView(in: rig.window) { $0.viewDidEndLiveResize() }
        rig.window.contentView?.layoutSubtreeIfNeeded()
    }

    static func screenSizes(_ root: LayoutRootView) -> [CGSize] { root.screenViews.values.map(\.frame.size) }

    @Test func aWindowLiveResizeFitsTheReservedWorkspacesScreensOnceAfterIt() throws {
        let rig = Self.make()
        defer { rig.window.closeAfterTest() }
        #expect(rig.spareView.frame.size == rig.host.bounds.size, "SETUP: the reserved workspace waits at the content's size")
        #expect(!rig.spareView.frame.intersects(rig.host.bounds), "SETUP: off screen")
        #expect(!rig.spare.isLive && rig.shown.isLive, "SETUP: only the shown workspace's root is live")
        try #require(!rig.spare.screenViews.isEmpty && !rig.shown.screenViews.isEmpty, "SETUP: both roots have a screen")

        var steps = 0, shownFitted = 0, spareFitted = 0
        var spareBefore = Self.screenSizes(rig.spare)
        Self.drag(rig) { _ in
            steps += 1
            if Self.screenSizes(rig.shown).allSatisfy({ $0 == rig.shown.bounds.size }) { shownFitted += 1 }
            let now = Self.screenSizes(rig.spare)
            if now != spareBefore { spareFitted += 1 }
            spareBefore = now
        }
        print("RESERVED-WORKSPACE steps=\(steps) shown_fitted=\(shownFitted) reserved_fitted=\(spareFitted)")
        #expect(shownFitted == steps, "SETUP: the shown workspace fits its screens in each step (\(shownFitted) of \(steps))")
        #expect(spareFitted == 0, "the reserved workspace fitted its screens in \(spareFitted) of \(steps) window resize steps nobody sees it in")

        #expect(rig.spareView.frame.size == rig.host.bounds.size, "after the resize the reserved workspace is at the content's size: \(rig.spareView.frame.size) in \(rig.host.bounds.size)")
        #expect(Self.screenSizes(rig.spare).allSatisfy { $0 == rig.spare.bounds.size },
                "after the resize its screens fit it: \(Self.screenSizes(rig.spare)) in \(rig.spare.bounds.size)")
        #expect(!rig.spareView.frame.intersects(rig.host.bounds), "still off screen")

        // At rest it follows the window again (a resize that is not live: zoom, a display change).
        rig.window.setContentSize(NSSize(width: 1000, height: 660))
        rig.window.contentView?.layoutSubtreeIfNeeded()
        #expect(Self.screenSizes(rig.spare).allSatisfy { $0 == rig.spare.bounds.size }, "at rest its screens follow the window")
    }

    /// A Cmd-N in a drag shows the reserved workspace (`WindowRootView.show`): its root goes live and fits its screens
    /// at once, and from then on follows the window in each step, as the shown workspace it now is.
    @Test func aReservedWorkspaceShownInADragFitsAtOnceAndFollowsFromThen() {
        let rig = Self.make()
        defer { rig.window.closeAfterTest() }
        var fittedAfterShow = 0, stepsAfterShow = 0
        Self.drag(rig) { index in
            if index == 20 {
                // What `WindowRootView.show(_:)` does to the workspace it shows.
                rig.spareView.frame = rig.host.bounds
                rig.spareView.autoresizingMask = [.width, .height]
                rig.spareView.setParked(false)
                #expect(rig.spare.isLive, "SETUP: shown, its root is live")
                #expect(Self.screenSizes(rig.spare).allSatisfy { $0 == rig.spare.bounds.size },
                        "shown in a drag, its screens fit it at once: \(Self.screenSizes(rig.spare)) in \(rig.spare.bounds.size)")
            } else if index > 20 {
                stepsAfterShow += 1
                if Self.screenSizes(rig.spare).allSatisfy({ $0 == rig.spare.bounds.size }) { fittedAfterShow += 1 }
            }
        }
        #expect(fittedAfterShow == stepsAfterShow, "shown, it fitted its screens in \(fittedAfterShow) of \(stepsAfterShow) steps")
    }
}
