import AppKit
import CmuxNextDesign
import CmuxNextTestSupport
@testable import CmuxNextLayout
import QuartzCore
import Testing

/// `PaneCommitMotionTests`, a pane that comes with no pane that gives it room: a new column at the end of a strip, a
/// new row under rows that fill their column. No pane gets smaller, so no pane's edge leads it in: it grows in from
/// the edge that it shares with the pane before it, on the act's spring, also when a camera moves to show it. It never
/// shows whole in the frame that shows the act. A dock that lies over the strip takes no room and shows whole at once.
extension PaneCommitMotionTests {
    struct Arrival: CustomTestStringConvertible, Sendable {
        let name: String
        var testDescription: String { name }
    }

    /// Each one starts on the edge that faces `p2`: the strip's new column on its leading edge, the row on its top edge.
    /// The row's camera moves `p2` up over the row's rect, but `p2` gives it no room.
    nonisolated static let arrivals = [Arrival(name: "a column at the end of the strip"), Arrival(name: "a row under the last row")]
    /// A dock that lies over `p2`'s trailing part: it takes no pane's room.
    nonisolated static let dock = Arrival(name: "a dock that lies over the strip")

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

    /// The dock comes over the strip and no pane moves: the frame that shows it has the dock whole at its place, with
    /// no move, and no pane in flight. A dock lies over the panes; it does not open between them.
    @Test func aDockThatLiesOverTheStripShowsWholeInTheFrameThatShowsIt() throws {
        let (before, after, _) = Self.layouts(of: Self.dock)
        let harness = Commit.Harness(before, focused: "p2", holds: false) { $0.rowsEnabledOverride = true }
        defer { harness.window.closeAfterTest() }
        harness.model.newColumnWidthModeOverride = .matchCurrent
        Self.movePanes(harness)
        Commit.rest(harness)
        let screen = try #require(harness.screen)
        try #require(Self.hosts(of: screen)["p3"] == nil && !Self.inFlight(screen), "SETUP: the screen does not rest without p3")

        harness.model.apply(screens: after)
        harness.model.focus("p3", notify: false)
        let rest = Commit.Rest(harness.model.screens, in: screen, style: harness.root.context.style)
        harness.root.syncWithModel()
        _ = harness.root.advanceFrame(Self.dt)

        let host = try #require(Self.hosts(of: screen)["p3"], "the frame that shows the dock does not show it")
        let layer = try #require(host.layer), place = try #require(rest.panes["p3"], "SETUP: the dock has no place at rest")
        let move = Self.move(of: layer)
        #expect(!move.moves && Commit.near(host.frame, place), "the dock does not show whole at its place \(place): \(host.frame), move from \(move.start)")
        #expect(!Self.inFlight(screen), "a pane moves at a dock that takes no pane's room")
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
