import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextDesign
import CmuxNextDesignTokens
@testable import CmuxNextLayout
import CmuxNextTabs
@testable import CmuxNextTerminal
import CmuxNextTestSupport
import Foundation
import Testing

/// Regression tests and benchmarks for Cmd-D split speed, zero-size content thrash, and Cmd-T tab-row shift.
@MainActor
@Suite(.serialized, .closesItsWindows)
struct CmdDSplitSpeedAndShiftTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    /// A `PaneCommitSurface` simulating an in-tree Chromium page (`CEFTabContentView`): reports ready
    /// synchronously in `commitWillResize` without drawing ahead on shrink, and counts `commitDidShow`
    /// and `paneMotionDidSettle` notifications.
    private final class SyncReadySurface: PaneLayoutCommitTests.Content, PaneCommitSurface, PaneMotionSettling {
        var reportsSynchronously = true
        var awaitsFirstPicture = false
        private var pendingReady: (@MainActor () -> Void)?
        private(set) var asks: [CGSize] = []
        private(set) var shows = 0
        private(set) var settled = 0

        var commitAwaitsFirstPicture: Bool { awaitsFirstPicture }

        func commitWillResize(by change: CGSize, ready: @escaping @MainActor () -> Void) {
            asks.append(change)
            if reportsSynchronously {
                ready()
            } else {
                pendingReady = ready
            }
        }

        func report() {
            let ready = pendingReady
            pendingReady = nil
            ready?()
        }

        func commitDidShow() { shows += 1 }
        func paneMotionDidSettle() { settled += 1 }
    }

    private final class SyncSurfaceProvider: LayoutPaneContentProvider {
        let synchronous: Bool
        private(set) var surfaces: [PaneID: SyncReadySurface] = [:]

        init(synchronous: Bool) { self.synchronous = synchronous }

        func makeContentView(for pane: PaneID) -> NSView {
            let surface = SyncReadySurface()
            surface.reportsSynchronously = synchronous
            surface.wantsLayer = true
            surfaces[pane] = surface
            return surface
        }
    }

    private static func makeHarness(synchronous: Bool) -> (provider: SyncSurfaceProvider, model: LayoutModel, root: LayoutRootView, window: NSWindow) {
        let provider = SyncSurfaceProvider(synchronous: synchronous)
        let model = LayoutModel(screens: PaneLayoutCommitTests.pair, activeScreenID: "s", focusedPane: PaneLayoutCommitTests.left)
        let root = LayoutRootView(model: model, contentProvider: provider)
        root.context.reduceMotionOverride = true
        root.frame = NSRect(x: 0, y: 0, width: 1200, height: 800)
        let window = NSWindow(contentRect: root.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = root
        root.driver.attach(to: window)
        root.layoutSubtreeIfNeeded()
        root.syncWithModel()
        while root.advanceFrame(PaneMotionBench.frameBudget) {}
        return (provider, model, root, window)
    }

    /// Shrinking split (Cmd-D on Chat / Browser / New Tab) whose resized surfaces report ready synchronously
    /// commits on Frame 0 (0 extra display ticks waited) instead of stalling for an idle frame tick, and still
    /// delivers `notifyPaneMotionSettled()` + `commitDidShow()`.
    @Test func shrinkingSplitWithSynchronousSurfacesCommitsOnFrameZero() throws {
        let harness = Self.makeHarness(synchronous: true)
        defer { harness.window.closeAfterTest() }
        let screen = try #require(harness.root.screenViews["s"])
        let style = harness.root.context.style
        let left = try #require(harness.provider.surfaces[PaneLayoutCommitTests.left])

        harness.model.apply(screens: PaneLayoutCommitTests.pairSplit(.horizontal))
        let expected = PaneLayoutCommitTests.Rest(harness.model.screens, in: screen, style: style)
        harness.root.syncWithModel()

        #expect(!screen.frameInput.snapWaitsForContent, "shrinking split with synchronously ready surfaces must not wait for a display tick")
        #expect(expected.isShown(by: PaneLayoutCommitTests.shown(screen)), "shrinking split must be visible on Frame 0 in the key turn")
        let added = try #require(harness.provider.surfaces[PaneLayoutCommitTests.added])
        #expect(left.shows == 1, "resized pane must receive commitDidShow once on Frame 0")
        #expect(added.shows == 1, "new split pane must receive commitDidShow once on Frame 0")
        #expect(left.settled == 1, "resized pane must receive notifyPaneMotionSettled on Frame 0")
        #expect(!harness.root.advanceFrame(PaneMotionBench.frameBudget), "no extra frame ticks should be needed after Frame-0 commit")
    }

    /// Growing change (close / zoom) still holds for its display tick so CEF draw-ahead can lay out before commit;
    /// and a non-synchronous surface (terminal) still holds on split until it reports ready.
    @Test func growingChangeAndAsyncTerminalSurfaceStillHoldForTheirTick() throws {
        // 1. Growing change with synchronous surface (close restores left pane from half to full).
        let grow = Self.makeHarness(synchronous: true)
        defer { grow.window.closeAfterTest() }
        let growScreen = try #require(grow.root.screenViews["s"])
        grow.model.apply(screens: PaneLayoutCommitTests.pairSplit(.horizontal))
        grow.root.syncWithModel()
        while grow.root.advanceFrame(PaneMotionBench.frameBudget) {}

        grow.model.apply(screens: PaneLayoutCommitTests.pair)
        grow.root.syncWithModel()
        #expect(growScreen.frameInput.snapWaitsForContent, "growing change must still hold 1 tick for CEF draw-ahead")
        _ = grow.root.advanceFrame(PaneMotionBench.frameBudget)
        #expect(!growScreen.frameInput.snapWaitsForContent)

        // 2. Non-synchronous surface (terminal) on shrinking split still holds until ready.
        let asyncSplit = Self.makeHarness(synchronous: false)
        defer { asyncSplit.window.closeAfterTest() }
        let asyncScreen = try #require(asyncSplit.root.screenViews["s"])
        let left = try #require(asyncSplit.provider.surfaces[PaneLayoutCommitTests.left])

        asyncSplit.model.apply(screens: PaneLayoutCommitTests.pairSplit(.horizontal))
        asyncSplit.root.syncWithModel()
        #expect(asyncScreen.frameInput.snapWaitsForContent, "async terminal surface must still hold for its reflowed frame")
        left.report()
        _ = asyncSplit.root.advanceFrame(PaneMotionBench.frameBudget)
        #expect(!asyncScreen.frameInput.snapWaitsForContent)
    }

    /// Installing content into a brand-new 0x0 split pane uses `projectedContentSize` (or preserves pre-sized
    /// TerminalHostView / New Tab size) instead of crushing it to 0x0 and triggering a second resize on reveal.
    @Test func splitInstallUsesProjectedContentSizeInsteadOfZero() throws {
        let projected = CGSize(width: 680, height: 800)
        let paneView = PaneContentView(stripModel: TabStripModel(), reveal: LaunchReveal(deadline: .zero))
        paneView.frame = .zero
        paneView.contentHost.frame = .zero
        paneView.projectedContentSize = { projected }

        // 1. TerminalHostView created with initialFrame == projected must stay at projected size (never crushed to 0x0).
        let terminal = TerminalHostView(initialFrame: NSRect(origin: .zero, size: projected), initialScale: 2)
        #expect(paneTargetHostBounds(for: terminal, in: paneView).size == projected)
        _ = paneView.show(terminal)
        #expect(terminal.frame.size == projected, "split terminal must keep its projected size while host is 0x0")

        // Without projectedContentSize, a pre-sized TerminalHostView still must not be crushed to 0x0.
        let fallbackPane = PaneContentView(stripModel: TabStripModel(), reveal: LaunchReveal(deadline: .zero))
        fallbackPane.frame = .zero
        fallbackPane.contentHost.frame = .zero
        #expect(paneTargetHostBounds(for: terminal, in: fallbackPane).size == projected)

        // 2. New Tab AgentPaneView installed into a 0x0 split pane takes projected size directly instead of 0x0.
        let model = AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent))
        let page = try #require(AgentPaneView(model: model, source: .bundled(URL(filePath: "/dev/null")), pageHost: false))
        defer { page.close() }
        page.frame = NSRect(origin: .zero, size: CGSize(width: 1200, height: 800))

        let splitPane = PaneContentView(stripModel: TabStripModel(), reveal: LaunchReveal(deadline: .zero))
        splitPane.frame = .zero
        splitPane.contentHost.frame = .zero
        splitPane.projectedContentSize = { projected }
        _ = splitPane.show(page)
        #expect(page.frame.size == projected, "split New Tab spare must take projected split size directly, never 0x0")

        // When the split pane receives its real frame matching `projected`, the New Tab page needs zero resize.
        let stripH = splitPane.stripHeight
        splitPane.frame = NSRect(x: 0, y: 0, width: projected.width, height: projected.height + stripH)
        splitPane.layoutSubtreeIfNeeded()
        #expect(abs(page.frame.width - projected.width) <= 0.5 && abs(page.frame.height - projected.height) <= 0.5)
    }

    /// Cmd-T from a tab-row-sharing Chat (whose `contentHost` fills the full pane height) pre-sizes a New Tab
    /// page to the non-`fillsPane` contentHost height under `.separate` omnibar placement (0 pt vertical jump).
    @Test func cmdTFromTabRowSharingChatPreSizesNewTabToNonFillsPaneHeight() throws {
        guard OmnibarPlacement.current == .separate else { return }
        let paneView = PaneContentView(stripModel: TabStripModel(), reveal: LaunchReveal(deadline: .zero))
        paneView.frame = NSRect(x: 0, y: 0, width: 1400, height: 836)
        // Simulate a tab-row-sharing Chat whose contentHost fills the entire pane (including behind the tab strip).
        paneView.contentHost.frame = paneView.bounds
        let expected = PaneTargetGeometry.contentHostRect(
            in: paneView.bounds,
            chrome: .terminal(hidesStrip: paneView.hidesStrip, barOnBottom: paneView.barPosition == .bottom, verticalTabWidth: paneView.reservedVerticalTabWidth, stripHeightOverride: paneView.stripHeight),
            chromeMetrics: .current, scale: paneView.targetBackingScale
        ).size
        try #require(expected.height < paneView.bounds.height, "fixture: strip must consume vertical height")

        let model = AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent))
        let page = try #require(AgentPaneView(model: model, source: .bundled(URL(filePath: "/dev/null")), pageHost: false))
        defer { page.close() }
        let target = paneTargetHostBounds(for: page, in: paneView)
        #expect(abs(target.height - expected.height) <= 0.5, "New Tab must pre-size to non-fillsPane height (\(expected.height)), not full chat height (\(target.height))")
    }

    /// A transient 0x0 layout pass on a new split pane must not prematurely clear its New Tab move cover.
    @Test func launchImageCoverSurvivesZeroSizeLayoutPass() {
        let paneView = PaneContentView(stripModel: TabStripModel(), reveal: LaunchReveal(deadline: .zero))
        paneView.frame = .zero
        paneView.contentHost.frame = .zero
        let cover = NSView(frame: NSRect(x: 0, y: 0, width: 680, height: 800))
        paneView.launchImageView = cover
        paneView.launchImageSizes = [CGSize(width: 680, height: 800)]
        paneView.contentHost.addSubview(cover)

        paneView.layout()
        #expect(paneView.launchImageView === cover, "0x0 layout pass must not drop the split New Tab move cover")
    }

    /// Benchmark: compares shrinking synchronous-surface Cmd-D split commit latency & ticks waited (0 ticks)
    /// against an async waiting-surface split (1+ ticks) over 50 iterations.
    @Test func benchmarkShrinkingSplitCommitLatency() throws {
        let syncHarness = Self.makeHarness(synchronous: true)
        defer { syncHarness.window.closeAfterTest() }
        let syncScreen = try #require(syncHarness.root.screenViews["s"])

        let asyncHarness = Self.makeHarness(synchronous: false)
        defer { asyncHarness.window.closeAfterTest() }
        let asyncScreen = try #require(asyncHarness.root.screenViews["s"])

        let iterations = 50
        var syncTicks = 0
        var asyncTicks = 0
        let syncStart = ContinuousClock.now
        for _ in 0..<iterations {
            syncHarness.model.apply(screens: PaneLayoutCommitTests.pairSplit(.horizontal))
            syncHarness.root.syncWithModel()
            if syncScreen.frameInput.snapWaitsForContent { syncTicks += 1 }
            while syncHarness.root.advanceFrame(PaneMotionBench.frameBudget) {}
            syncHarness.model.apply(screens: PaneLayoutCommitTests.pair)
            syncHarness.root.syncWithModel()
            while syncHarness.root.advanceFrame(PaneMotionBench.frameBudget) {}
        }
        let syncMs = Double(syncStart.duration(to: .now).components.attoseconds) / 1e15 / Double(iterations)

        let asyncStart = ContinuousClock.now
        for _ in 0..<iterations {
            asyncHarness.model.apply(screens: PaneLayoutCommitTests.pairSplit(.horizontal))
            asyncHarness.root.syncWithModel()
            if asyncScreen.frameInput.snapWaitsForContent {
                asyncTicks += 1
                asyncHarness.provider.surfaces[PaneLayoutCommitTests.left]?.report()
            }
            while asyncHarness.root.advanceFrame(PaneMotionBench.frameBudget) {}
            asyncHarness.model.apply(screens: PaneLayoutCommitTests.pair)
            asyncHarness.root.syncWithModel()
            while asyncHarness.root.advanceFrame(PaneMotionBench.frameBudget) {}
        }
        let asyncMs = Double(asyncStart.duration(to: .now).components.attoseconds) / 1e15 / Double(iterations)

        print("CmdDSplitBench: syncSplitWaitTicks=\(syncTicks)/\(iterations) (\(String(format: "%.3f", syncMs)) ms/iter) vs asyncWaitTicks=\(asyncTicks)/\(iterations) (\(String(format: "%.3f", asyncMs)) ms/iter)")
        #expect(syncTicks == 0, "shrinking synchronous-surface split must wait 0 display ticks across all \(iterations) splits")
        #expect(asyncTicks == iterations, "async-surface split baseline must wait on all \(iterations) splits")
    }

    /// Split content size math must compute exact target chrome height independent of the source pane's
    /// current bounds (e.g. 0x0 during rapid consecutive Cmd-D) or hidden strip state.
    @Test func splitChromeContentSizeMatchesTargetGeometry() {
        let paneSize = CGSize(width: 680, height: 836)
        let actual = PaneTargetGeometry.splitContentSize(for: paneSize, barOnBottom: false, verticalTabWidth: 0, chromeMetrics: .current, scale: 2)
        let expected = PaneTargetGeometry.contentHostRect(
            in: CGRect(origin: .zero, size: paneSize),
            chrome: .terminal(barOnBottom: false, verticalTabWidth: 0),
            chromeMetrics: .current, scale: 2
        ).size
        #expect(actual == expected)
        #expect(actual.width == 680 && actual.height < paneSize.height && actual.height > 700)
    }
}
