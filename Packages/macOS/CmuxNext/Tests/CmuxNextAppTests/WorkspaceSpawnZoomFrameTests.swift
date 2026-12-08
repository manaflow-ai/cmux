import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextBridge
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDesign
@testable import CmuxNextLayout
import CmuxNextSidebar
import CmuxNextTabs
@testable import CmuxNextTerminal
import CmuxNextTestSupport
import Foundation
import Testing

/// Regression suite for `CMUX-2241`, `CMUX-2242`, `CMUX-2243`, and `CMUX-2277`:
/// - `Cmd+D x 8 -> Cmd+N` (both terminal spawn Root Cause A and New Tab Page spare Root Cause B)
/// - Zero pre-layout `800x600` Ghostty sizing & `pendingForcedReport` preservation on zero bounds
/// - Size-before-unhide in `PaneContentView.install` and `WindowRootView.show`
/// - `WorkspaceContentView+PaintHold` child mismatch, deferred `WindowEntryHandoff` view, and scale mismatch checks
@MainActor
@Suite(.closesItsWindows)
struct WorkspaceSpawnZoomFrameTests {
    private static let sampleMetrics = PaneChromeMetrics(stripHeight: 32, tabHeight: 24, panePadding: 0)
    private static let cellPixels2x = CGSize(width: 16, height: 32)

    /// Builds a 9-pane horizontal split chain (`Cmd+D` 8 times), then checks that a `Cmd+N`
    /// single-pane spawn computes the full workspace grid and full content size rather than the 1/9th sliver.
    @Test func cmdDx8ThenCmdNComputesFullWorkspaceTerminalGridAndNewTabContentSize() throws {
        var tree: SplitNode = .leaf(LayoutPaneID(rawValue: "p0"))
        for i in 1...8 {
            tree = .split(CmuxNextLayout.SplitID(rawValue: "s\(i)"), axis: .horizontal, ratio: Double(i) / Double(i + 1),
                          a: tree, b: .leaf(LayoutPaneID(rawValue: "p\(i)")))
        }
        let solver = PaneTargetGeometry(
            windowContentBounds: CGRect(x: 0, y: 0, width: 1440, height: 900),
            windowScale: 2, docks: WindowDocks(), dockGap: 4, screenCount: 1,
            screenBarHeight: 30, style: LayoutStyle(), chromeMetrics: Self.sampleMetrics
        )
        let estimate: TargetTerminalSizing.GridEstimator = { size, scale in
            NewTerminalGrid.estimate(hostSize: size, scale: scale, cellPixels: Self.cellPixels2x, padding: .ghosttyDefault)
                .map { CellSize(cols: $0.columns, rows: $0.rows) }
        }

        let ninthRect = try #require(solver.rects(for: LayoutPaneID(rawValue: "p8"), in: .splits(tree), chrome: .terminal()))
        let sliverGrid = try #require(estimate(ninthRect.contentHost.size, ninthRect.scale))
        let cmdNGrid = try #require(TargetTerminalSizing.singlePaneCellSize(solver: solver, estimate: estimate))
        let cmdNNewTabSize = try #require(TargetTerminalSizing.singlePaneContentSize(solver: solver))

        #expect(sliverGrid.cols < 30, "expected 1/9th split pane to be a narrow sliver, got \(sliverGrid)")
        #expect(cmdNGrid.cols > sliverGrid.cols * 6, "Cmd+N terminal grid \(cmdNGrid) must be full workspace width, not sliver \(sliverGrid)")
        #expect(cmdNNewTabSize.width > ninthRect.contentHost.width * 6, "Cmd+N New Tab target size \(cmdNNewTabSize) must be full workspace width")
    }

    /// `TerminalSurfaceView` must not initialize at hardcoded `800x600` or drop `pendingForcedReport` on zero bounds.
    @Test func terminalSurfaceViewAvoidsPreLayout800x600AndPreservesPendingForcedReportOnZeroBounds() throws {
        nonisolated final class GridRecordingIO: TerminalIO, Sendable {
            let events: AsyncStream<TerminalIOEvent>
            private let cont: AsyncStream<TerminalIOEvent>.Continuation
            private let recorded = Mutex<[(Int, Int)]>([])
            var grids: [(Int, Int)] { recorded.withLock { $0 } }
            init() { (events, cont) = AsyncStream<TerminalIOEvent>.makeStream() }
            func finish() { cont.finish() }
            func write(_ data: Data) async {}
            func resize(cols: Int, rows: Int, pixelWidth: Int, pixelHeight: Int) async {
                guard cols > 0, rows > 0 else { return }
                recorded.withLock { $0.append((cols, rows)) }
            }
        }

        let zeroIO = GridRecordingIO()
        defer { zeroIO.finish() }
        let zeroSession = TerminalSession(io: zeroIO, initialFrame: .zero, initialScale: 2)
        defer { zeroSession.close() }
        let zeroView = zeroSession.surfaceView
        #expect(zeroView.frame.size == .zero)
        #expect(zeroView.presentation.explicitBackingScale == 2)
        #expect(zeroView.pendingForcedReport, "zero-bounds init must keep pendingForcedReport armed")

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 920, height: 610), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.closeAfterTest() }
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 920, height: 610))
        window.contentView = host

        // Adding at zero bounds must NOT emit a fake 800x600 grid report or consume pendingForcedReport.
        host.addSubview(zeroSession.view)
        zeroSession.view.layoutSubtreeIfNeeded()
        #expect(zeroIO.grids.isEmpty, "zero-bounds surface emitted premature grid report: \(zeroIO.grids)")
        #expect(zeroView.pendingForcedReport, "zero-bounds layout must not consume pendingForcedReport")

        // Pre-sized view starts directly at target bounds and target scale (never 800x600).
        let targetRect = NSRect(x: 0, y: 0, width: 920, height: 610)
        let preIO = GridRecordingIO()
        defer { preIO.finish() }
        let preSession = TerminalSession(io: preIO, initialFrame: targetRect, initialScale: 2)
        defer { preSession.close() }
        #expect(preSession.surfaceView.frame == targetRect)
        #expect(preSession.surfaceView.presentation.explicitBackingScale == 2)
    }

    /// Both `PaneContentView.install(_:replacing:)` and `WindowRootView.show(_:)` must invoke
    /// `prepareForReveal(targetRect:scale:)` BEFORE unhiding or adding to the window hierarchy.
    @Test func sizeBeforeUnhidePreparesTargetBoundsBeforeViewDidUnhideAndWindowEntry() throws {
        final class RevealSpyView: NSView, RevealPreparable, PaneParkableContent {
            var events: [String] = []
            var preparedSizes: [CGSize] = []
            var sizeAtUnhide: CGSize?
            var sizeAtWindowEntry: CGSize?

            func prepareForReveal(targetRect: CGRect, scale: CGFloat) {
                events.append("prepare(hidden=\(isHidden),inWin=\(window != nil))")
                preparedSizes.append(targetRect.size)
                frame = targetRect
            }

            override func viewDidUnhide() {
                super.viewDidUnhide()
                events.append("unhide")
                sizeAtUnhide = bounds.size
            }

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                if window != nil {
                    events.append("window")
                    sizeAtWindowEntry = bounds.size
                }
            }
        }

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.closeAfterTest() }
        let hostContainer = NSView(frame: NSRect(x: 0, y: 0, width: 1000, height: 700))
        window.contentView = hostContainer

        let paneView = PaneContentView(stripModel: TabStripModel())
        paneView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        hostContainer.addSubview(paneView)
        paneView.layoutSubtreeIfNeeded()

        // 1. Fresh install: prepareForReveal must precede addSubview / viewDidMoveToWindow.
        let spy = RevealSpyView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        paneView.install(spy)
        let expectedHostSize = paneView.contentHost.bounds.size
        #expect(spy.events.first == "prepare(hidden=false,inWin=false)")
        #expect(spy.sizeAtWindowEntry == expectedHostSize)

        // 2. Parked reveal after pane resize: prepareForReveal must run while still hidden, before viewDidUnhide.
        paneView.retire(spy)
        #expect(spy.isHidden)
        paneView.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)
        paneView.layoutSubtreeIfNeeded()
        let resizedHostSize = paneView.contentHost.bounds.size
        #expect(resizedHostSize != expectedHostSize)

        spy.events.removeAll()
        paneView.install(spy)
        #expect(spy.events.first == "prepare(hidden=true,inWin=true)")
        #expect(spy.events.contains("unhide"))
        #expect(spy.sizeAtUnhide == resizedHostSize, "viewDidUnhide saw stale size \(String(describing: spy.sizeAtUnhide)) instead of \(resizedHostSize)")

        // 3. WindowRootView.show(_:) prepares incoming view before adding / unhiding.
        let root = WindowRootView(sidebar: SidebarContainerView(model: SidebarModel()))
        root.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)
        window.contentView = root
        root.layoutSubtreeIfNeeded()
        let workspaceSpy = RevealSpyView(frame: NSRect(x: 0, y: 0, width: 150, height: 150))
        root.show(workspaceSpy)
        #expect(workspaceSpy.events.first == "prepare(hidden=false,inWin=false)")
        #expect(workspaceSpy.sizeAtWindowEntry == root.contentHost.bounds.size)
    }

    /// `WorkspaceContentView+PaintHold` must NOT bypass paint hold when a child surface or deferred
    /// `WindowEntryHandoff` view mismatches the expected target size, or when backing scale changes.
    @Test func workspacePaintHoldCatchesChildSizeMismatchDeferredHandoffAndScaleMismatch() {
        final class FakeRedrawPage: NSView, WorkspacePageRedrawing {
            var hasDrawnFrame = true
            var needsRevealRedraw = false
            func whenRedrawn(_ body: @escaping () -> Void) { body() }
            func revealLayoutDone() {}
        }

        final class FakePendingHost: NSView, RevealPendingHosting {
            var pendingRevealView: NSView?
            var expectedContentSizeForReveal: CGSize?
        }

        let layout = NSView(frame: NSRect(x: 0, y: 0, width: 1000, height: 700))
        let wsView = WorkspaceContentView(layoutView: layout, bar: TabStripView(model: TabStripModel()))
        wsView.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)
        wsView.explicitBackingScale = 2
        wsView.pendingRevealTarget = (size: CGSize(width: 1000, height: 700), scale: 2)

        // Gap 1: WorkspaceContentView matches superview size, but child page inside pane host is still at sliver size.
        let host = FakePendingHost(frame: NSRect(x: 0, y: 0, width: 1000, height: 700))
        host.expectedContentSizeForReveal = CGSize(width: 1000, height: 668)
        let sliverPage = FakeRedrawPage(frame: NSRect(x: 0, y: 0, width: 160, height: 668))
        host.addSubview(sliverPage)
        layout.addSubview(host)
        #expect(wsView.awaitsFirstPaint, "must hold paint when child surface mismatches expected pane content size")

        // When child matches expected size and scale matches, paint hold is bypassed (0 ms).
        sliverPage.frame = NSRect(x: 0, y: 0, width: 1000, height: 668)
        #expect(!wsView.awaitsFirstPaint, "settled child at exact target size and scale should show immediately")

        // Gap 2: Deferred WindowEntryHandoff view (not yet in subviews) mismatches expected size.
        sliverPage.removeFromSuperview()
        let deferred = FakeRedrawPage(frame: NSRect(x: 0, y: 0, width: 200, height: 668))
        host.pendingRevealView = deferred
        #expect(wsView.awaitsFirstPaint, "must hold paint for deferred WindowEntryHandoff view at wrong size")

        // Gap 3: Backing scale mismatch (1x -> 2x display move).
        deferred.frame = NSRect(x: 0, y: 0, width: 1000, height: 668)
        wsView.explicitBackingScale = 1
        wsView.pendingRevealTarget = (size: CGSize(width: 1000, height: 700), scale: 2)
        #expect(wsView.awaitsFirstPaint, "must hold paint when explicit backing scale mismatches target display scale")
    }
}
