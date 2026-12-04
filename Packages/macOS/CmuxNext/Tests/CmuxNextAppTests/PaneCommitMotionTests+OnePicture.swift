import AppKit
import CmuxNextDesign
import CmuxNextTestSupport
@testable import CmuxNextLayout
import QuartzCore
import Testing

/// `PaneCommitMotionTests`, one picture at each point: in each frame of a pane's move, each point of the screen shows
/// the content of at most one pane. A pane that a close took out stays under the panes that take its room until the
/// motion's end, and a pane over it hides nothing in a see-through window: the pane under shows only where no pane over
/// it is. Before, a close with two panes that move (the middle of three columns: both neighbours grow; the first
/// column: two panes move) cut no hole, and a close beside a pane that shows at its place at once (a page, which does
/// not ride) cut no hole for that pane: the text of two panes showed at one place for 30 to 250 ms.
///
/// The oracle reads the real layers that the render server gets: each shown pane's host rect at a part of its move
/// (`move(of:)`, the act's one spring for every animation of the act), less the hole of each mask on its clip at that
/// part. Every point that two panes draw is a fault.
extension PaneCommitMotionTests {
    /// Where `host` draws at `part` of the act's moves: its host's rect, and the holes of its clip's masks, in the
    /// screen's coordinates (the screen, the host and the clip are flipped, as their layers are).
    static func drawn(_ host: PaneHostView, at part: CGFloat, on screen: ScreenContentView) -> (rect: CGRect, holes: [CGRect]) {
        guard let layer = host.layer, let clip = host.clipView.layer else { return (.null, []) }
        let rect = move(of: layer).rect(at: part)
        // Every hole mask's coordinates are the clip's less its bounds origin (`PaneCommitMotion+Cut`), at the clip's
        // place at that part.
        let clipAt = move(of: clip).rect(at: part)
        let base = CGPoint(x: rect.minX + clipAt.minX, y: rect.minY + clipAt.minY)
        let holes = PaneCommitMotion.holes(of: clip).compactMap { mask -> CGRect? in
            guard let parts = mask.sublayers, parts.count == 4 else { return nil }
            let edge = parts.map { move(of: $0).rect(at: part) }
            let hole = CGRect(x: edge[2].maxX, y: edge[0].maxY, width: edge[3].minX - edge[2].maxX, height: edge[1].minY - edge[0].maxY)
            return hole.offsetBy(dx: base.x, dy: base.y)
        }
        return (rect, holes)
    }

    /// The area of `screen` that two or more panes draw at `part` of the act's moves, and the panes that draw there.
    static func doubled(on screen: ScreenContentView, at part: CGFloat) -> (area: CGFloat, panes: Set<PaneID>) {
        let shown = hosts(of: screen).mapValues { drawn($0, at: part, on: screen) }.filter { !$0.value.rect.isNull }
        let edges = shown.values.flatMap { [$0.rect] + $0.holes }
        let columns = Set(edges.flatMap { [$0.minX, $0.maxX] }).sorted(), rows = Set(edges.flatMap { [$0.minY, $0.maxY] }).sorted()
        var area: CGFloat = 0, panes = Set<PaneID>()
        for (left, right) in zip(columns, columns.dropFirst()) where right - left > 0.01 {
            for (top, bottom) in zip(rows, rows.dropFirst()) where bottom - top > 0.01 {
                let middle = CGPoint(x: (left + right) / 2, y: (top + bottom) / 2)
                let drawing = shown.filter { _, at in at.rect.contains(middle) && !at.holes.contains { $0.contains(middle) } }.keys
                guard drawing.count > 1 else { continue }
                area += (right - left) * (bottom - top)
                panes.formUnion(drawing)
            }
        }
        return (area, panes)
    }

    /// Expects one picture at each point at the start, the middle and the end of the act's moves: the area that two
    /// panes draw is no more than a hairline along the screen's edges (rounding to the pixel grid).
    static func expectOnePicture(on screen: ScreenContentView, _ name: String, sourceLocation: SourceLocation = #_sourceLocation) {
        let slack = screen.bounds.width + screen.bounds.height
        for part in [0, 0.5, 1] as [CGFloat] {
            let double = doubled(on: screen, at: part)
            #expect(double.area <= slack, "\(name): at \(part) of the move \(double.panes.map(\.rawValue).sorted()) draw at one place, \(Int(double.area)) pt2",
                    sourceLocation: sourceLocation)
        }
    }

    /// The panes `ids` in a row, each one third of the screen wide.
    static func three(_ ids: [PaneID]) -> [LayoutScreen] {
        Commit.screen(.split("r1", axis: .horizontal, ratio: 1.0 / 3, a: .leaf(ids[0]), b: .split("r2", axis: .horizontal, ratio: 0.5, a: .leaf(ids[1]), b: .leaf(ids[2]))))
    }

    /// `pane`'s content shows a view that does not ride (a page drawn in its own window, in the app): an act shows it at
    /// its new rect at once.
    static func showsAPage(_ pane: PaneID, in harness: Commit.Harness) {
        guard let content = harness.provider.contents[pane] else { return }
        let area = PaneContentAreaView(frame: content.bounds)
        area.autoresizingMask = [.width, .height]
        let page = NSView(frame: area.bounds)
        page.autoresizingMask = [.width, .height]
        area.addSubview(page)
        content.addSubview(area)
    }

    struct Close: CustomTestStringConvertible, Sendable {
        let name: String
        var testDescription: String { name }
    }

    nonisolated static let closes = [Close(name: "the middle of three"), Close(name: "the first of three"), Close(name: "the middle beside a page"),
                                     Close(name: "the middle row of a column beside a column"), Close(name: "a middle column of a strip scrolled to its end")]

    /// The panes `ids` in a row, each as wide.
    static func row(_ ids: [PaneID], tag: Int = 0) -> SplitNode {
        guard ids.count > 1 else { return .leaf(ids[0]) }
        return .split(SplitID("q\(tag)"), axis: .horizontal, ratio: 1.0 / Double(ids.count), a: .leaf(ids[0]), b: row(Array(ids.dropFirst()), tag: tag + 1))
    }

    /// The layouts before and after `close`, the pane that it takes out, and the pane whose content shows a page.
    static func layouts(of close: Close) -> (before: [LayoutScreen], after: [LayoutScreen], closed: PaneID, page: PaneID?) {
        let pair = { (a: PaneID, b: PaneID) in Commit.screen(.split("r1", axis: .horizontal, ratio: 0.5, a: .leaf(a), b: .leaf(b))) }
        switch close.name {
        case "a middle column of a strip scrolled to its end": return (Commit.strip([1, 2, 3, 4]), Commit.strip([1, 2, 4]), "p3", nil)
        case "the middle of three": return (three(["a", "b", "c"]), pair("a", "c"), "b", nil)
        case "the first of three": return (three(["a", "b", "c"]), Commit.screen(.split("r2", axis: .horizontal, ratio: 0.5, a: .leaf("b"), b: .leaf("c"))), "a", nil)
        case "the middle beside a page": return (three(["a", "b", "c"]), pair("a", "c"), "b", "c")
        default:
            let rows = SplitNode.split("v1", axis: .vertical, ratio: 1.0 / 3, a: .leaf("a"), b: .split("v2", axis: .vertical, ratio: 0.5, a: .leaf("b"), b: .leaf("c")))
            let left = SplitNode.split("v1", axis: .vertical, ratio: 0.5, a: .leaf("a"), b: .leaf("c"))
            return (Commit.screen(.split("cols", axis: .horizontal, ratio: 0.5, a: rows, b: .leaf("d"))),
                    Commit.screen(.split("cols", axis: .horizontal, ratio: 0.5, a: left, b: .leaf("d"))), "b", nil)
        }
    }

    /// `close` with the panes' move on, the first display frame after it stepped.
    static func closing(_ close: Close) throws -> (harness: Commit.Harness, screen: ScreenContentView, closed: PaneHostView) {
        let layouts = layouts(of: close)
        let strip = close.name.contains("strip")
        let harness = Commit.Harness(layouts.before, focused: strip ? "p4" : layouts.closed, holds: false) { if strip { $0.rowsEnabledOverride = true } }
        var begun = false
        defer { if !begun { harness.window.closeAfterTest() } }
        // The columns that stay keep their widths (no setting of the Mac the test runs on resizes them).
        harness.model.newColumnWidthModeOverride = .matchCurrent
        movePanes(harness)
        Commit.rest(harness)
        if let page = layouts.page { showsAPage(page, in: harness) }
        let screen = try #require(harness.screen)
        let closed = try #require(harness.root.context.hosts[layouts.closed], "SETUP: the pane that closes does not show")
        harness.model.apply(screens: layouts.after)
        harness.root.syncWithModel()
        _ = harness.root.advanceFrame(dt)
        begun = true
        return (harness, screen, closed)
    }

    /// The first frame after a close: the pane that the close took out shows under the panes that take its room, and
    /// at the start, the middle and the end of their moves no point shows two panes. The frame that ends the motion
    /// hides the pane that left and takes every hole away.
    @Test(arguments: closes)
    func aClosedPaneShowsOnlyWhereNoPaneOverItIs(_ close: Close) throws {
        let (harness, screen, closed) = try Self.closing(close)
        defer { harness.window.closeAfterTest() }
        guard Self.inFlight(screen) else {
            // A close that moves a camera shows in one frame (`PaneLayoutCommitTests+Cameras`): the pane that left is
            // gone in that frame, so it shows under no pane.
            #expect(close.name.contains("strip") && closed.isHidden, "\(close.name) shows in one frame, and the pane that it took out still shows")
            return
        }
        try #require(Self.hosts(of: screen).values.contains { $0 === closed }, "SETUP: the pane that the close took out does not show under the others")
        Self.expectOnePicture(on: screen, close.name)
        _ = Self.toTheEnd(harness, screen)
        #expect(closed.isHidden, "after the motion's end the pane that the close took out still shows")
        for host in Array(Self.hosts(of: screen).values) + [closed] {
            #expect(host.clipView.layer?.mask == nil, "after the motion's end \(host.pane)'s clip still has a mask")
        }
    }

    /// A second close while the first one's panes move (the middle of four columns, then the next pane two frames
    /// later): when both acts' moves end, both closed panes show only where no pane is over them, and the frame that
    /// ends the motion takes every hole away.
    @Test func aSecondCloseInTheMotionKeepsOnePictureAtEachPoint() throws {
        let four = { (ids: [PaneID]) in Commit.screen(Self.row(ids)) }
        let harness = Commit.Harness(four(["a", "b", "c", "d"]), focused: "b", holds: false)
        defer { harness.window.closeAfterTest() }
        movePanes(harness)
        Commit.rest(harness)
        let screen = try #require(harness.screen)
        let first = try #require(harness.root.context.hosts["b"]), second = try #require(harness.root.context.hosts["c"])
        harness.model.apply(screens: four(["a", "c", "d"]))
        harness.root.syncWithModel()
        for _ in 0..<2 { _ = harness.root.advanceFrame(Self.dt) }
        try #require(Self.inFlight(screen), "SETUP: the first close shows in one frame")
        harness.model.apply(screens: four(["a", "d"]))
        harness.root.syncWithModel()
        _ = harness.root.advanceFrame(Self.dt)
        try #require(Self.hosts(of: screen).values.contains { $0 === first } && Self.hosts(of: screen).values.contains { $0 === second },
                     "SETUP: the closed panes do not both show under the others")
        // Two acts' moves are at two parts of their springs: only their common end is one part of both.
        let double = Self.doubled(on: screen, at: 1)
        #expect(double.area <= screen.bounds.width + screen.bounds.height,
                "at the end of both closes' moves \(double.panes.map(\.rawValue).sorted()) draw at one place, \(Int(double.area)) pt2")
        _ = Self.toTheEnd(harness, screen)
        #expect(first.isHidden && second.isHidden, "after the motion's end a pane that a close took out still shows")
        for host in Array(Self.hosts(of: screen).values) + [first, second] {
            #expect(host.clipView.layer?.mask == nil, "after the motion's end \(host.pane)'s clip still has a mask")
        }
    }

    /// A zoom and an unzoom keep one picture at each point, as before: the zoom's covered panes and the unzoom's others
    /// show only outside the one pane that moves over them.
    @Test func aZoomAndAnUnzoomKeepOnePictureAtEachPoint() throws {
        let zoom = try Self.zooming(frames: 1)
        defer { zoom.harness.window.closeAfterTest() }
        try #require(Self.inFlight(zoom.screen), "SETUP: the zoom shows in one frame")
        Self.expectOnePicture(on: zoom.screen, "zoom")
        let unzoom = try Self.unzooming(frames: 1)
        defer { unzoom.zoom.harness.window.closeAfterTest() }
        try #require(Self.inFlight(unzoom.zoom.screen), "SETUP: the unzoom shows in one frame")
        Self.expectOnePicture(on: unzoom.zoom.screen, "unzoom")
    }
}
