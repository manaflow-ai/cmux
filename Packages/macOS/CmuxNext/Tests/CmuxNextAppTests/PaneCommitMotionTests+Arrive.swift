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

    /// Where `layer` shows `time` seconds after this turn's commit: its model frame plus each additive spring on its
    /// position and size at that point of its own way. A spring committed in an earlier turn is further on its way. The
    /// test's own reading of a spring (mass, stiffness, damping, velocity), not the product's.
    static func drawn(_ layer: CALayer, at time: Double) -> CGRect {
        let now = layer.convertTime(CACurrentMediaTime(), from: nil)
        var values = [layer.position.x, layer.position.y, layer.bounds.width, layer.bounds.height]
        for key in layer.animationKeys() ?? [] {
            guard let spring = layer.animation(forKey: key) as? CASpringAnimation, spring.isAdditive, let path = spring.keyPath else { continue }
            let t = time + (spring.beginTime == 0 ? 0 : now - spring.beginTime)
            let left = t <= 0 ? 1 : t >= spring.duration ? 0 : CGFloat(Self.left(mass: spring.mass, stiffness: spring.stiffness,
                                                                                  damping: spring.damping, velocity: spring.initialVelocity, at: t))
            for (index, value) in numbers(spring.fromValue, of: path) { values[index] += value * left }
        }
        let anchor = layer.anchorPoint
        return CGRect(x: values[0] - anchor.x * values[2], y: values[1] - anchor.y * values[3], width: values[2], height: values[3])
    }

    /// The part of its way from 1 to 0 that a damped spring has left after `t` seconds: x'' + (c/m) x' + (k/m) x = 0,
    /// x(0) = 1, x'(0) = -velocity.
    static func left(mass m: Double, stiffness k: Double, damping c: Double, velocity v: Double, at t: Double) -> Double {
        let w = (k / m).squareRoot(), z = c / (2 * (k * m).squareRoot())
        if abs(z - 1) < 1e-3 { return (1 + (w - v) * t) * exp(-w * t) }
        if z > 1 {
            let s = w * (z * z - 1).squareRoot(), fast = -z * w - s, slow = -z * w + s, part = (-v - fast) / (slow - fast)
            return part * exp(slow * t) + (1 - part) * exp(fast * t)
        }
        let d = w * (1 - z * z).squareRoot()
        return exp(-z * w * t) * (cos(d * t) + (z * w - v) / d * sin(d * t))
    }

    nonisolated static let seams = Seam.names.flatMap { name in [true, false].map { Seam(name: name, across: $0) } }

    /// The times after the split's commit at which the edges are read: the split's spring is settled after about 0.12 s.
    static let reads: [Double] = [0, 0.01, 0.025, 0.05, 0.1, 0.2]

    /// The new pane opens from the old seam of its neighbours: at every point of the move each of its edges keeps to
    /// the edge of the neighbour on that side, as far from it as at rest or closer (the neighbours' gap starts split
    /// in two), and never over it. Read where each layer shows at 6 times of the move (``drawn(_:at:)``). Before, an
    /// even split started the new pane on the far edge of one neighbour: it covered that neighbour while the other
    /// showed a gap. Only the arguments where two panes give room (an even split, a row of three) fail on that rule;
    /// the next two guard the cases where it was right.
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
        // From the raw origin and size: CGRect's minX and width standardize a size below zero.
        func lead(_ r: CGRect) -> CGFloat { seam.across ? r.origin.x : r.origin.y }
        func trail(_ r: CGRect) -> CGFloat { seam.across ? r.origin.x + r.size.width : r.origin.y + r.size.height }
        // The neighbours: the panes beside the new pane at rest, on each side of the axis of the split.
        let end = new.end
        let before = moves.filter { $0.key != "n" && abs(trail($0.value.end) - lead(end)) < 40 }
        let after = moves.filter { $0.key != "n" && abs(lead($0.value.end) - trail(end)) < 40 }
        try #require(before.count + after.count >= 1, "SETUP: the new pane has no neighbour at rest")
        let layers = shown.compactMapValues(\.layer)
        let newLayer = try #require(layers["n"])
        for time in Self.reads {
            let at = Self.drawn(newLayer, at: time)
            for (pane, move) in before {
                let gap = lead(at) - trail(Self.drawn(layers[pane] ?? newLayer, at: time)), rest = lead(end) - trail(move.end)
                #expect(gap > -1 && gap < rest + 1, "\(time) s into the move the new pane is \(gap) pt from \(pane) before it (at rest \(rest))")
            }
            for (pane, move) in after {
                let gap = lead(Self.drawn(layers[pane] ?? newLayer, at: time)) - trail(at), rest = lead(move.end) - trail(end)
                #expect(gap > -1 && gap < rest + 1, "\(time) s into the move the new pane is \(gap) pt from \(pane) after it (at rest \(rest))")
            }
        }
    }

    /// A split of the wider of two panes (70 % and 30 %) with even sizing, in a row and in a column: `a` gives the new
    /// pane `n` its room and keeps a third, and `c` grows to a third, so the old edge of `c` that faces `n` lies past
    /// `n`'s rect. At each moment of the move no point shows two panes (the one-picture oracle) and no more ground than
    /// at rest (the dividers) shows between the panes. Before, `c` did not count as a neighbour and `n` started at its
    /// own far edge: `a` covered `n` by about 53 pt in the first frames, with as much ground between `n` and `c`.
    @Test(arguments: [true, false])
    func aSplitOfTheWiderOfTwoPanesKeepsOnePictureAtEachPoint(across: Bool) throws {
        let axis: SplitAxis = across ? .horizontal : .vertical
        let before = SplitNode.split("s1", axis: axis, ratio: 0.7, a: .leaf("a"), b: .leaf("c"))
        let after = SplitNode.split("s1", axis: axis, ratio: 2.0 / 3, a: .split("s2", axis: axis, ratio: 0.5, a: .leaf("a"), b: .leaf("n")), b: .leaf("c"))
        let (harness, screen) = try Self.resting(Commit.screen(before), focused: "a")
        defer { harness.window.closeAfterTest() }
        let was = try #require(Self.hosts(of: screen)["c"]?.layer?.frame, "SETUP: c does not show before the split")
        Self.show(Commit.screen(after), in: harness)
        try #require(Self.inFlight(screen), "SETUP: the split shows in one frame")
        let hosts = Self.hosts(of: screen)
        let new = try #require(hosts["n"]?.layer?.frame, "the frame that shows the split does not show the new pane")
        let grown = try #require(hosts["c"]?.layer?.frame, "SETUP: c does not show after the split")
        func lead(_ r: CGRect) -> CGFloat { across ? r.minX : r.minY }
        func trail(_ r: CGRect) -> CGFloat { across ? r.maxX : r.maxY }
        try #require(trail(grown) - lead(grown) > trail(was) - lead(was) + 1 && lead(was) > trail(new) + 1,
                     "SETUP: c does not grow with its old edge past the new pane: c \(was) -> \(grown), n \(new)")
        let name = "a split of the wider of two panes \(across ? "in a row" : "in a column")"
        Self.expectOnePicture(on: screen, name)
        let act = try #require(Self.acts(on: screen).last, "SETUP: no act in flight")
        let slack = screen.bounds.width + screen.bounds.height, rest = Self.bare(on: screen, at: [act: 10])
        let panes: [PaneID] = ["a", "n", "c"]
        for moment in Self.moments(on: screen) {
            let ground = Self.bare(on: screen, at: moment)
            guard ground > rest + slack else { continue }
            let rects = panes.compactMap { pane in hosts[pane].map { "\(pane.rawValue) \(Self.drawn($0, at: moment).rect)" } }
            let at = Int(((moment[act] ?? 0) * 1000).rounded())
            Issue.record("\(name): at \(at) ms \(Int(ground)) pt2 of ground shows between the panes (at rest \(Int(rest))): \(rects)")
        }
    }

    /// A new row under `p1`, and in the same apply the column beside it gets narrower on its far side: `p2` is beside
    /// the new row and got smaller across, but its edge that faces the new row stays where it was and gave it no room.
    /// The new row takes its room from `p1` above it: it opens down from `p1`'s old bottom edge with its whole width.
    /// Before, `p2` counted as a neighbour that gave room across, and the row started as a sliver at its trailing edge.
    @Test func aNewRowBesideAColumnThatGetsNarrowerOnItsFarSideOpensFromThePaneAboveIt() throws {
        let harness = Commit.Harness(Commit.strip([1, 2]), focused: "p1", holds: false) { $0.rowsEnabledOverride = true }
        defer { harness.window.closeAfterTest() }
        Self.movePanes(harness)
        Commit.rest(harness)
        let screen = try #require(harness.screen)
        let rows = [LayoutRow(id: "r1", height: 500, root: .leaf("p1")), LayoutRow(id: "r2", height: 500, root: .leaf("p3"))]
        let chain = SplitNode.split("vr2", axis: .vertical, ratio: 0.5, a: rows[0].root, b: rows[1].root)
        let columns = [LayoutColumn(id: "c1", width: 0.5, root: chain, rows: rows), LayoutColumn(id: "c2", width: 0.4, root: .leaf("p2"))]
        harness.model.apply(screens: [LayoutScreen(id: "s", name: "s", layout: .columns(columns))])
        harness.model.focus("p3", notify: false)
        harness.root.syncWithModel()
        _ = harness.root.advanceFrame(Self.dt)
        let shown = Self.hosts(of: screen)
        let layer = try #require(shown["p3"]?.layer, "the frame that shows the new row does not show it")
        let above = try #require(shown["p1"]?.layer, "SETUP: the pane above the new row does not show")
        let beside = try #require(shown["p2"]?.layer, "SETUP: the column beside the new row does not show")
        let end = layer.frame, aboveMove = Self.move(of: above), besideMove = Self.move(of: beside)
        try #require(aboveMove.moves && aboveMove.start.size.height > aboveMove.end.size.height + 0.5, "SETUP: the pane above the new row does not get shorter")
        try #require(besideMove.moves && besideMove.start.size.width > besideMove.end.size.width + 0.5, "SETUP: the column beside the new row does not get narrower")
        try #require(abs(besideMove.start.origin.x - besideMove.end.origin.x) < 0.5, "SETUP: the near edge of the column beside the new row moves")
        try #require(beside.frame.minY < end.maxY && beside.frame.maxY > end.minY && beside.frame.minX >= end.maxX - 1,
                     "SETUP: the column is not beside the new row: \(beside.frame), \(end)")
        let move = Self.move(of: layer)
        #expect(move.moves, "the new row has no move: it shows whole in the frame that shows it")
        let start = move.start
        #expect(abs(start.size.width - end.size.width) < 1 && abs(start.origin.x - end.origin.x) < 1 && abs(start.size.height) < 1,
                "the new row's move starts at \(start): not with its whole width and no height (its place \(end))")
        // Raw origin and size: a negative size is not standardized away. The bottom edge of a flipped rect is its origin plus its height.
        let aboveBottom = aboveMove.start.origin.y + aboveMove.start.size.height
        #expect(abs(start.origin.y - aboveBottom) < 1, "the new row's move starts at y \(start.origin.y), not at the old bottom edge \(aboveBottom) of the pane above")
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
