import AppKit
import CmuxNextDesign
import CmuxNextTestSupport
@testable import CmuxNextLayout
import QuartzCore
import Testing

/// `PaneCommitMotionTests`, a pane that comes with no pane that gives it room: a new column at the end of a strip, a
/// new row under rows that fill their column, a dock that lies over the strip. No pane gets smaller, so no pane's edge
/// leads it in: it grows in from the edge that it shares with the pane before it, on the camera's spring when the
/// camera moves to show it. It never shows whole in the frame that shows the act.
extension PaneCommitMotionTests {
    struct Arrival: CustomTestStringConvertible, Sendable {
        let name: String
        var testDescription: String { name }
    }

    /// Each one starts on the edge that faces `p2`: the strip's new column and the dock on their leading edge, the row
    /// on its top edge. The row's camera moves `p2` up over the row's rect, but `p2` gives it no room.
    nonisolated static let arrivals = [Arrival(name: "a column at the end of the strip"), Arrival(name: "a row under the last row"),
                                       Arrival(name: "a dock that lies over the strip")]

    /// The layouts before and after the arrival; the pane that comes is `p3`, the pane before it `p2`. The dock lies over
    /// `p2`'s trailing part, and the strip keeps its width.
    static func layouts(of arrival: Arrival) -> (before: [LayoutScreen], after: [LayoutScreen], across: Bool) {
        switch arrival.name {
        case arrivals[0].name: return (Commit.strip([1, 2]), Commit.strip([1, 2, 3]), true)
        case arrivals[1].name: return (Commit.rows([500, 500]), Commit.rows([500, 500, 500]), false)
        default:
            let strip = [1, 2].map { LayoutColumn(id: ColumnID("c\($0)"), width: 0.5, root: .leaf(PaneID("p\($0)"))) }
            let dock = LayoutColumn(id: "c3", width: 0.3, root: .leaf("p3"), dock: DockColumn(edge: .right, mode: .overlay))
            return (Commit.strip([1, 2]), [LayoutScreen(id: "s", name: "s", layout: .columns(strip + [dock]))], true)
        }
    }

    /// The frame that shows the arrival has a move on the new pane's layer. It starts with no room on the edge that
    /// faces the pane before it, with that pane's span on the other axis, and ends at the pane's place. The move does
    /// not pass its end and takes more than three frames.
    @Test(arguments: arrivals)
    func aPaneThatTookNoPanesRoomGrowsInFromThePaneBeforeIt(_ arrival: Arrival) throws {
        let (before, after, across) = Self.layouts(of: arrival)
        let harness = Commit.Harness(before, focused: "p2", holds: false) { $0.rowsEnabledOverride = true }
        defer { harness.window.closeAfterTest() }
        // The columns that stay keep their widths (no setting of the Mac the test runs on resizes them).
        harness.model.newColumnWidthModeOverride = .matchCurrent
        Self.movePanes(harness)
        Commit.rest(harness)
        let screen = try #require(harness.screen)
        try #require(Self.hosts(of: screen)["p3"] == nil && !Self.inFlight(screen), "SETUP: the screen does not rest without p3")

        harness.model.apply(screens: after)
        // The focus goes to the new pane, as the key that makes it moves it: its camera starts to show it.
        harness.model.focus("p3", notify: false)
        harness.root.syncWithModel()
        _ = harness.root.advanceFrame(Self.dt)

        let shown = Self.hosts(of: screen)
        let layer = try #require(shown["p3"]?.layer, "the frame that shows the act does not show the new pane")
        let beside = try #require(shown["p2"]?.layer?.frame, "SETUP: the pane before the new one does not show")
        let move = Self.move(of: layer)
        #expect(move.moves, "the new pane has no move on its layer: it shows whole in the frame that shows the act")
        #expect(move.issues.isEmpty, "the new pane: \(move.issues)")
        let end = layer.frame, start = move.start
        #expect(Commit.near(move.end, end), "the new pane's move ends at \(move.end), not at its place \(end)")
        if across {
            let edge = beside.midX < end.midX ? end.minX : end.maxX
            #expect(abs(start.size.width) < 1 && abs(start.origin.x - edge) < 1 && abs(start.minY - end.minY) < 1 && abs(start.height - end.height) < 1,
                    "the new column's move starts at \(start): not with no width on its edge at \(edge), at its height \(end)")
        } else {
            let edge = beside.midY < end.midY ? end.minY : end.maxY
            #expect(abs(start.size.height) < 1 && abs(start.origin.y - edge) < 1 && abs(start.minX - end.minX) < 1 && abs(start.width - end.width) < 1,
                    "the new row's move starts at \(start): not with no height on its edge at \(edge), at its width \(end)")
        }
        #expect(move.animations.allSatisfy(Self.hasNoBounce), "the new pane's move passes its end: \(move.animations.map(Self.timing))")
        let ticks = Self.toTheEnd(harness, screen).ticks
        #expect(ticks > 3, "the new pane's move took \(ticks) frames: it pops in")
    }

    /// A split that takes room from the panes beside the new pane, in a row (left to right) or in a column (top to
    /// bottom). `before` and `after` are the screen's split trees; the new pane is `n`.
    struct Seam: CustomTestStringConvertible, Sendable {
        let name: String
        let across: Bool
        var testDescription: String { "\(name), \(across ? "in a row" : "in a column")" }

        /// Split right (or down) of `a` in `[a, c]` with even sizing: thirds; with halving: `a` gives half of its room;
        /// split of the middle pane `b` in `[a, b, c]` at thirds: quarters; split of the last pane `c` in `[a, c]`: thirds.
        var trees: (before: SplitNode, after: SplitNode) {
            let axis: SplitAxis = across ? .horizontal : .vertical
            func split(_ id: String, _ ratio: Double, _ a: SplitNode, _ b: SplitNode) -> SplitNode { .split(SplitID(id), axis: axis, ratio: ratio, a: a, b: b) }
            switch name {
            case Self.names[0]: return (split("s1", 0.5, .leaf("a"), .leaf("c")),
                                        split("s1", 2.0 / 3, split("s2", 0.5, .leaf("a"), .leaf("n")), .leaf("c")))
            case Self.names[1]: return (split("s1", 0.5, .leaf("a"), .leaf("c")),
                                        split("s1", 0.5, split("s2", 0.5, .leaf("a"), .leaf("n")), .leaf("c")))
            case Self.names[2]:
                return (split("s1", 1.0 / 3, .leaf("a"), split("s2", 0.5, .leaf("b"), .leaf("c"))),
                        split("s1", 0.25, .leaf("a"), split("s2", 2.0 / 3, split("s3", 0.5, .leaf("b"), .leaf("n")), .leaf("c"))))
            default: return (split("s1", 0.5, .leaf("a"), .leaf("c")), split("s1", 1.0 / 3, .leaf("a"), split("s2", 0.5, .leaf("c"), .leaf("n"))))
            }
        }

        nonisolated static let names = ["an even split between two panes", "an uneven split between two panes", "a split in a row of three",
                                        "the new pane is last in the row"]
    }

    nonisolated static let seams = Seam.names.flatMap { name in [true, false].map { Seam(name: name, across: $0) } }

    /// The new pane opens from the old seam of its neighbours: at every point of the move each of its edges keeps to
    /// the edge of the neighbour on that side, as far from it as at rest or closer (the neighbours' gap starts split
    /// in two), and never over it. Read at 5 points of the move; one spring moves every pane, so each layer is at the
    /// same part of its way. Before, an even split started the new pane on the far edge of one neighbour: it covered
    /// that neighbour while the other showed a gap. Only the arguments where two panes give room (an even split, a row
    /// of three) fail on that rule; the other two guard the cases where it was right.
    @Test(arguments: seams)
    func aSplitsNewPaneKeepsToBothNeighboursAtEveryPointOfItsMove(_ seam: Seam) throws {
        let trees = seam.trees
        let harness = Commit.Harness(Commit.screen(trees.before), focused: "a", holds: false)
        defer { harness.window.closeAfterTest() }
        Self.movePanes(harness)
        Commit.rest(harness)
        let screen = try #require(harness.screen)
        harness.model.apply(screens: Commit.screen(trees.after))
        harness.model.focus("n", notify: false)
        harness.root.syncWithModel()
        _ = harness.root.advanceFrame(Self.dt)

        let shown = Self.hosts(of: screen)
        let moves = shown.compactMapValues { host in
            host.layer.map { layer in Self.move(of: layer).moves ? Self.move(of: layer) : Move(start: layer.frame, end: layer.frame) }
        }
        let new = try #require(moves["n"], "the frame that shows the split does not show the new pane")
        #expect(new.moves, "the new pane has no move: it shows whole in the frame that shows the split")
        func lead(_ r: CGRect) -> CGFloat { seam.across ? r.minX : r.minY }
        func trail(_ r: CGRect) -> CGFloat { seam.across ? r.maxX : r.maxY }
        // The neighbours: the panes beside the new pane at rest, on each side of the axis of the split.
        let end = new.end
        let before = moves.filter { $0.key != "n" && abs(trail($0.value.end) - lead(end)) < 40 }
        let after = moves.filter { $0.key != "n" && abs(lead($0.value.end) - trail(end)) < 40 }
        try #require(before.count + after.count >= 1, "SETUP: the new pane has no neighbour at rest")
        for part in [0, 0.25, 0.5, 0.75, 1] as [CGFloat] {
            let at = new.rect(at: part)
            for (pane, move) in before {
                let gap = lead(at) - trail(move.rect(at: part)), rest = lead(end) - trail(move.end)
                #expect(gap > -1 && gap < rest + 1, "at \(part) of the move the new pane is \(gap) pt from \(pane) before it (at rest \(rest))")
            }
            for (pane, move) in after {
                let gap = lead(move.rect(at: part)) - trail(at), rest = lead(move.end) - trail(end)
                #expect(gap > -1 && gap < rest + 1, "at \(part) of the move the new pane is \(gap) pt from \(pane) after it (at rest \(rest))")
            }
        }
    }

    /// A close of the middle one of three panes in a row: the panes on both sides grow into its room. The left pane
    /// shows a page that does not ride. It only grows where it is, so it shows at its new rect from the frame that
    /// shows the close; the right pane still moves into the room. Before, the one pane that does not ride showed the
    /// whole close in one frame.
    @Test func aCloseWithAPaneThatDoesNotRideStillMovesTheOtherPanes() throws {
        let three = SplitNode.split(SplitID("pair"), axis: .horizontal, ratio: 1.0 / 3, a: .leaf(Commit.left),
                                    b: .split(SplitID("rest"), axis: .horizontal, ratio: 0.5, a: .leaf(Commit.added), b: .leaf(Commit.right)))
        let harness = Commit.Harness(Commit.screen(three), focused: Commit.left, holds: false)
        defer { harness.window.closeAfterTest() }
        Self.movePanes(harness)
        Commit.rest(harness)
        let screen = try #require(harness.screen)
        let content = try #require(harness.provider.contents[Commit.left], "SETUP: the left pane has no content")
        let area = PaneContentAreaView(frame: content.bounds)
        area.autoresizingMask = [.width, .height]
        let page = StandInPage(frame: area.bounds)
        page.autoresizingMask = [.width, .height]
        area.addSubview(page)
        content.addSubview(area)
        let was = Self.hosts(of: screen).compactMapValues { $0.layer?.frame }
        let left = try #require(was[Commit.left]), right = try #require(was[Commit.right])

        harness.model.apply(screens: Commit.pair)
        harness.root.syncWithModel()
        _ = harness.root.advanceFrame(Self.dt)

        let shown = Self.hosts(of: screen)
        let leftLayer = try #require(shown[Commit.left]?.layer), rightLayer = try #require(shown[Commit.right]?.layer)
        try #require(leftLayer.frame.contains(left) && leftLayer.frame.width > left.width + 1 && rightLayer.frame.contains(right)
                     && rightLayer.frame.width > right.width + 1, "SETUP: the panes on both sides do not grow into the closed pane's room")
        #expect(!Self.move(of: leftLayer).moves, "the pane that does not ride has a move: its page's own window does not follow its clip")
        let move = Self.move(of: rightLayer)
        #expect(move.moves && Commit.near(move.start, right), "the right pane does not move from where it showed (\(right)): \(move.start)")
        #expect(Self.toTheEnd(harness, screen).ticks > 3, "the close shows in three frames or fewer")
    }
}
