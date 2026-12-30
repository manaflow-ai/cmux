import CmuxNextDesignTestSupport
import AppKit
@testable import CmuxNextApp
import CmuxNextDesign
@testable import CmuxNextLayout
import CmuxNextTestSupport
import Testing

/// While a page window shows, every divider hit area has a click-catching panel above the pages
/// (`DividerMouseCatchers`). Each frame of a layout motion (the same panes going to another ratio
/// or width on a spring, a keyboard resize, a column scroll) moves the dividers, so each frame
/// moved every moving divider's panel (one window server move each) and re-ran divider hover: at
/// 30 panes 64 % of `advanceFrame` (a profile at b553d0648b1). Nobody grabs a
/// divider on a spring: the window's catcher areas, which every panel follows, change once when
/// the layout lands and never during the motion. A split, a close and a zoom have no motion: each
/// is one commit (`PaneLayoutCommitTests`).
@MainActor @Suite(.serialized, .closesItsWindows, .inTreePagesOff) struct DividerCatcherMotionTests {
    final class Panes: LayoutPaneContentProvider {
        func makeContentView(for pane: PaneID) -> NSView { NSView() }
    }

    /// A shell window whose content is a layout of two side-by-side panes, its overlay layer
    /// adopting the layout's plane, as the app wires them; the test drives the frames.
    struct Layout {
        let window: ShellWindow
        let model: LayoutModel
        let root: LayoutRootView
        let provider = Panes()

        init() {
            _ = NSApplication.shared
            let column = LayoutColumn(id: "c", width: 1, root: .split("s", axis: .horizontal, ratio: 0.5, a: .leaf("a"), b: .leaf("b")))
            model = LayoutModel(screens: [LayoutScreen(id: "s", name: "s", layout: .columns([column]))], activeScreenID: "s", focusedPane: "a")
            model.followsDesignMetrics = false
            root = LayoutRootView(model: model, contentProvider: provider)
            root.context.reduceMotionOverride = false
            window = ShellWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800), styleMask: [.titled, .resizable],
                                 backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = root
            root.layoutSubtreeIfNeeded()
            // The test is the clock: the display link never ticks.
            root.driver.isManual = true
            settle()
        }

        @discardableResult
        func settle() -> Int {
            var frames = 0
            while frames < 480, root.advanceFrame(1.0 / 120) { frames += 1 }
            return frames
        }

        var catcherAreas: [CGRect] { window.overlayLayer.catcherAreas.map(\.rect) }
        var dividerAreas: [CGRect] { window.overlayLayer.dividerAreas.map(\.rect) }
    }

    /// The two panes go to another ratio on a spring: the divider moves on every frame of it, and
    /// its catcher area moves once, when the spring lands.
    @Test func aRatioChangeMovesNoCatcherAreaUntilItLands() throws {
        let layout = Layout()
        defer { layout.window.close() }
        let before = layout.catcherAreas
        try #require(!before.isEmpty, "the split's divider has a catcher area: \(layout.window.overlayLayer.dividerAreas)")

        // The same two panes at another ratio (an equalize, another client's divider): the divider springs left.
        let column = LayoutColumn(id: "c", width: 1, root: .split("s", axis: .horizontal, ratio: 1.0 / 3, a: .leaf("a"), b: .leaf("b")))
        layout.model.apply(screens: [LayoutScreen(id: "s", name: "s", layout: .columns([column]))])
        layout.root.syncWithModel()

        var springFrames = 0, catcherChangesInMotion = 0, dividerChangesInMotion = 0
        var lastCatchers = layout.catcherAreas, lastDividers = layout.dividerAreas
        while springFrames < 480, layout.root.advanceFrame(1.0 / 120) {
            springFrames += 1
            if layout.catcherAreas != lastCatchers { catcherChangesInMotion += 1 }
            if layout.dividerAreas != lastDividers { dividerChangesInMotion += 1 }
            (lastCatchers, lastDividers) = (layout.catcherAreas, layout.dividerAreas)
        }
        try #require(springFrames > 4 && dividerChangesInMotion > 4, "the ratio change animated: \(springFrames) frames, dividers moved \(dividerChangesInMotion)")
        // The frame the spring landed in returned false: the catchers follow there, once.
        #expect(catcherChangesInMotion <= 1, "catcher areas changed on \(catcherChangesInMotion) of \(springFrames) spring frames")
        #expect(layout.catcherAreas == layout.dividerAreas, "at rest the catchers cover the dividers: \(layout.catcherAreas) vs \(layout.dividerAreas)")
        #expect(layout.catcherAreas.count == before.count && layout.catcherAreas != before,
                "the divider's area did not follow it to its place at rest: \(before) -> \(layout.catcherAreas)")
    }

    /// A split gives its new divider a catcher area in the frame that shows the split. A split is one commit with no
    /// motion, so no landing brings the catchers along: the frame tick that places the new divider does.
    @Test func aSplitGivesTheNewDividerItsCatcherAreaInTheFrameThatShowsTheSplit() throws {
        let layout = Layout()
        defer { layout.window.close() }
        let before = layout.catcherAreas
        try #require(!before.isEmpty, "the split's divider has a catcher area: \(layout.window.overlayLayer.dividerAreas)")

        // The right pane splits: a third pane, and a second divider.
        let halves = SplitNode.split("new", axis: .horizontal, ratio: 0.5, a: .leaf("b"), b: .leaf("added"))
        let column = LayoutColumn(id: "c", width: 1, root: .split("s", axis: .horizontal, ratio: 0.5, a: .leaf("a"), b: halves))
        layout.model.apply(screens: [LayoutScreen(id: "s", name: "s", layout: .columns([column]))])
        layout.root.syncWithModel()
        _ = layout.root.advanceFrame(1.0 / 120)

        #expect(layout.catcherAreas == layout.dividerAreas,
                "the frame that shows the split left the catchers off the dividers: \(layout.catcherAreas) vs \(layout.dividerAreas)")
        #expect(layout.catcherAreas.count == before.count + 1, "the new divider has no catcher area: \(before) -> \(layout.catcherAreas)")
    }

    /// What one divider drag event costs the layout and the window (`LayoutWorkProbe`), for a split divider and a
    /// column edge in a strip beside a right dock: each event's model writes and syncs, geometry computes
    /// (reconciles), presentation passes, pane chrome updates, host frames, strip clips and ring masks, catcher
    /// area changes, page update requests and display link starts. A drag moves its panes in the event's own
    /// turn through the model's observation, and leaves the catcher panels where they are until it lands.
    @Test func dividerDragWorkPerEvent() async throws {
        let layout = ScreenLayout.columns([
            LayoutColumn(id: "c0", width: 0.4, root: .split("x", axis: .horizontal, ratio: 0.5, a: .leaf("p1"), b: .leaf("p2"))),
            LayoutColumn(id: "c1", width: 0.4, root: .split("y", axis: .vertical, ratio: 0.5, a: .leaf("p3"), b: .leaf("p4"))),
            LayoutColumn(id: "c2", width: 0.4, root: .leaf("p5")),
            LayoutColumn(id: "dock", width: 0.25, root: .leaf("chat"), dock: DockColumn(edge: .right, mode: .docked)),
        ])
        for kind in [DividerHandleView.Kind.split("x"), .columnEdge("c0")] {
            let probe = LayoutWorkProbe(layout, focused: "p1")
            defer { probe.close() }
            let handle = try #require(probe.screen.dividerViews[kind], "no handle \(kind)")
            let start = probe.screen.convert(CGPoint(x: handle.frame.midX, y: handle.frame.midY), to: nil)
            _ = await probe.measure { handle.mouseDown(with: probe.event(.leftMouseDown, start)) }
            var moves = LayoutWorkProbe.Counts()
            let steps = 60
            var point = start
            for step in 1...steps {
                point = CGPoint(x: start.x + 80 * CGFloat(sin(Double(step) / Double(steps) * 2 * .pi)), y: start.y)
                moves = moves + (await probe.measure { handle.mouseDragged(with: probe.event(.leftMouseDragged, point)) })
            }
            let release = await probe.measure { handle.mouseUp(with: probe.event(.leftMouseUp, point)) }
            probe.settle()
            let name = if case .split = kind { "split" } else { "column" }
            print(moves.line("drag-\(name)-move", steps: steps))
            print(release.line("drag-\(name)-release", steps: 1))
            #expect(moves.presentations <= steps, "\(name): \(moves.presentations) presentation passes over \(steps) moves")
            #expect(moves.catcherChanges == 0, "\(name): the catcher areas moved on \(moves.catcherChanges) of \(steps) moves")
            // A column edge may spring the camera to its anchor; a split divider's drag moves nothing on a spring: it
            // asks for exactly the one frame each event's pointer is written in (here every move is a frame of its own).
            if case .split = kind { #expect(moves.ticks == steps, "\(name): \(moves.ticks) frame ticks for \(steps) moves with nothing on a spring") }
            #expect(probe.window.overlayLayer.catcherAreas == probe.window.overlayLayer.dividerAreas,
                    "\(name): at rest the catchers cover the dividers")
        }
    }
}
