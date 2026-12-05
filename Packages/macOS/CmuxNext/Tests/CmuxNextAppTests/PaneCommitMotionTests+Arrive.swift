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
    /// bottom). `before` and `after` are the screen's split trees; the new pane is `n`. `closed`: a close that comes
    /// first, whose panes still grow when the split comes.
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
            case Self.names[3]: return (split("s1", 0.5, .leaf("a"), .leaf("c")), split("s1", 1.0 / 3, .leaf("a"), split("s2", 0.5, .leaf("c"), .leaf("n"))))
            default: return (split("s1", 1.0 / 3, .leaf("a"), split("s2", 0.5, .leaf("b"), .leaf("c"))),
                             split("s1", 2.0 / 3, split("s3", 0.5, .leaf("a"), .leaf("n")), .leaf("c")))
            }
        }

        /// Close `b` of `[a, b, c]`: `a` and `c` grow into its room, and the split of `a` comes while they still move.
        var closed: SplitNode? {
            name == Self.names[4] ? .split(SplitID("s1"), axis: across ? .horizontal : .vertical, ratio: 0.5, a: .leaf("a"), b: .leaf("c")) : nil
        }

        nonisolated static let names = ["an even split between two panes", "an uneven split between two panes", "a split in a row of three",
                                        "the new pane is last in the row", "a close, then a split"]
    }

    /// How far into a close's move the split comes: the close's moves were committed that long before.
    static let closeRan: CFTimeInterval = 0.05

    /// Where `layer` shows `time` seconds after this turn's commit: its model frame plus each additive spring on its
    /// position and size at that point of its own way. A spring committed in an earlier turn is further on its way. The
    /// test's own reading of a spring (mass, stiffness, damping, velocity), not the product's. `now`: the media time of
    /// this turn's commit (nil: read the clock now); layers that share a spring are compared at one `now`, else the real
    /// time between two reads moves the spring between them.
    static func drawn(_ layer: CALayer, at time: Double, now commit: CFTimeInterval? = nil) -> CGRect {
        let now = layer.convertTime(commit ?? CACurrentMediaTime(), from: nil)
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

    /// Gives each move on the host layers of `screen` the begin time that the commit of its turn gives it, `ago`
    /// seconds before now: a test turn has no commit, so its moves would start with the next act's. Returns that begin
    /// time (media time).
    @discardableResult
    static func committed(_ screen: ScreenContentView, ago: CFTimeInterval) -> CFTimeInterval {
        let commit = CACurrentMediaTime() - ago // one commit: one begin time for every layer
        for case let host as PaneHostView in screen.subviews {
            guard let layer = host.layer else { continue }
            let begin = layer.convertTime(commit, from: nil)
            for key in layer.animationKeys() ?? [] where key.hasPrefix("pane.commit.") {
                guard let animation = layer.animation(forKey: key)?.copy() as? CAAnimation, animation.beginTime == 0 else { continue }
                animation.beginTime = begin
                layer.add(animation, forKey: key)
            }
        }
        return commit
    }

    nonisolated static let seams = Seam.names.flatMap { name in [true, false].map { Seam(name: name, across: $0) } }

    /// The times after the split's commit at which the edges are read: the split's spring is settled after about 0.12 s.
    static let reads: [Double] = [0, 0.01, 0.025, 0.05, 0.1, 0.2]

    /// The new pane opens from the old seam of its neighbours: at every point of the move each of its edges keeps to
    /// the edge of the neighbour on that side, as far from it as at rest or closer (the neighbours' gap starts split
    /// in two), and never over it. Read where each layer shows at 6 times of the move (``drawn(_:at:)``). Before, an
    /// even split started the new pane on the far edge of one neighbour: it covered that neighbour while the other
    /// showed a gap. Only the arguments where two panes give room (an even split, a row of three) fail on that rule;
    /// the next two guard the cases where it was right. A close, then a split: the neighbours still grow from the close
    /// when the split comes, and the new pane started on their places at rest, not where they show: a gap on each side
    /// until the close's spring ended. Two layers that share a spring are read at one instant, the act's commit.
    @Test(arguments: seams)
    func aSplitsNewPaneKeepsToBothNeighboursAtEveryPointOfItsMove(_ seam: Seam) throws {
        let trees = seam.trees
        let harness = Commit.Harness(Commit.screen(trees.before), focused: "a", holds: false) { if seam.closed != nil { Self.drawLines($0) } }
        defer { harness.window.closeAfterTest() }
        Self.movePanes(harness)
        Commit.rest(harness)
        let screen = try #require(harness.screen)
        var now: CFTimeInterval?
        if let closed = seam.closed {
            harness.model.apply(screens: Commit.screen(closed))
            harness.root.syncWithModel()
            _ = harness.root.advanceFrame(Self.dt)
            try #require(Self.inFlight(screen), "SETUP: the close does not move")
            now = Self.committed(screen, ago: Self.closeRan) + Self.closeRan
        }
        let lines = Set(screen.dividerViews.values.map(ObjectIdentifier.init))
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
            let at = Self.drawn(newLayer, at: time, now: now)
            for (pane, move) in before {
                let gap = lead(at) - trail(Self.drawn(layers[pane] ?? newLayer, at: time, now: now)), rest = lead(end) - trail(move.end)
                #expect(gap > -1 && gap < rest + 1, "\(time) s into the move the new pane is \(gap) pt from \(pane) before it (at rest \(rest))")
            }
            for (pane, move) in after {
                let gap = lead(Self.drawn(layers[pane] ?? newLayer, at: time, now: now)) - trail(at), rest = lead(move.end) - trail(end)
                #expect(gap > -1 && gap < rest + 1, "\(time) s into the move the new pane is \(gap) pt from \(pane) after it (at rest \(rest))")
            }
            guard seam.closed != nil else { continue }
            let misses = Self.newLineMisses(on: screen, before: lines, new: newLayer, at: time, now: now)
            if time == 0 { try #require(!misses.isEmpty, "SETUP: the split made no line on an edge of the new pane") }
            #expect(misses.allSatisfy { abs($0) < 1 }, "\(time) s into the move a new line is off the new pane's edge by \(misses) pt")
        }
    }

    /// Lines between panes at rest (`layout.paneSeparation` dividers), whatever the Mac's settings say.
    static func drawLines(_ model: LayoutModel) {
        model.followsDesignMetrics = false
        model.baseStyle.showsPaneBorder = false
        model.baseStyle.paneSeparation = .dividers
    }

    /// How far, at `time`, each divider line that the act made (a view not in `before`) on an edge of the new pane's
    /// layer `new` is off that edge: its move against the edge's move, across the line. Empty: no such line. `now`: as in
    /// ``drawn(_:at:now:)``, one instant for the pane and its lines.
    static func newLineMisses(on screen: ScreenContentView, before: Set<ObjectIdentifier>, new: CALayer, at time: Double,
                              now: CFTimeInterval? = nil) -> [CGFloat] {
        let pane = new.frame, at = drawn(new, at: time, now: now)
        let edges = (lead: at.origin, trail: CGPoint(x: at.origin.x + at.size.width, y: at.origin.y + at.size.height))
        return screen.dividerViews.values.compactMap { view -> CGFloat? in
            guard !view.isHidden, !before.contains(ObjectIdentifier(view)), let line = view.layer else { return nil }
            let rest = line.frame, shown = drawn(line, at: time, now: now), reach = max(4, min(rest.width, rest.height))
            if rest.height >= rest.width, rest.minY < pane.maxY, rest.maxY > pane.minY {
                if abs(rest.midX - pane.minX) <= reach { return (shown.midX - rest.midX) - (edges.lead.x - pane.minX) }
                if abs(rest.midX - pane.maxX) <= reach { return (shown.midX - rest.midX) - (edges.trail.x - pane.maxX) }
            } else if rest.width > rest.height, rest.minX < pane.maxX, rest.maxX > pane.minX {
                if abs(rest.midY - pane.minY) <= reach { return (shown.midY - rest.midY) - (edges.lead.y - pane.minY) }
                if abs(rest.midY - pane.maxY) <= reach { return (shown.midY - rest.midY) - (edges.trail.y - pane.maxY) }
            }
            return nil
        }
    }

    /// The opacity that `layer` shows `time` seconds after this turn's commit: its own plus each additive step of
    /// `opacity` on it at that point of its way (a gate that hides a layer until it has room). `now` as in ``drawn(_:at:now:)``.
    static func opacity(_ layer: CALayer, at time: Double, now commit: CFTimeInterval? = nil) -> Float {
        let now = layer.convertTime(commit ?? CACurrentMediaTime(), from: nil)
        var value = layer.opacity
        for key in layer.animationKeys() ?? [] {
            guard let step = layer.animation(forKey: key) as? CAKeyframeAnimation, step.keyPath == "opacity", step.isAdditive,
                  let values = step.values as? [NSNumber], let times = step.keyTimes, step.duration > 0 else { continue }
            let t = time + (step.beginTime == 0 ? 0 : now - step.beginTime)
            guard t >= 0, t < step.duration else { continue }
            let index = times.lastIndex { $0.doubleValue <= t / step.duration } ?? 0
            value += values[min(index, values.count - 1)].floatValue
        }
        return value
    }

    /// A close in a strip, then, two frames later, a new column past the view's edge that the focus shows: the column
    /// before it still moves from the close (it shows on the trailing side of its place), and the camera moves. The new
    /// column's leading edge is on that column's drawn edge in each frame in which it shows; while its leading edge,
    /// there, is past its trailing edge it has less than no room and shows no pixel, and it shows from the first frame
    /// in which it has room. Before, it started on the place of that column at rest: under the part of that column
    /// that was still on its way.
    @Test func aNewColumnBesideAColumnThatStillMovesShowsOnlyOnItsDrawnEdge() throws {
        let harness = Commit.Harness(Commit.strip([1, 2, 3]), focused: "p1", holds: false) { $0.rowsEnabledOverride = true; Self.drawLines($0) }
        defer { harness.window.closeAfterTest() }
        harness.model.newColumnWidthModeOverride = .matchCurrent
        Self.movePanes(harness)
        Commit.rest(harness)
        let screen = try #require(harness.screen)
        harness.model.apply(screens: Commit.strip([1, 3]))
        harness.root.syncWithModel()
        for _ in 0..<2 { _ = harness.root.advanceFrame(Self.dt) }
        try #require(Self.inFlight(screen), "SETUP: the close shows in one frame")
        // Two layers that share a spring are read at one instant: the act's commit, 2 frames after the close's.
        let now = Self.committed(screen, ago: 2 * Self.dt) + 2 * Self.dt
        let lines = Set(screen.dividerViews.values.map(ObjectIdentifier.init))

        harness.model.apply(screens: Commit.strip([1, 3, 4]))
        harness.model.focus("p4", notify: false)
        harness.root.syncWithModel()
        _ = harness.root.advanceFrame(Self.dt)
        let shown = Self.hosts(of: screen)
        let new = try #require(shown["p4"]?.layer, "the frame that shows the new column does not show it")
        let before = try #require(shown["p3"]?.layer, "SETUP: the column before the new one does not show")
        try #require(Self.move(of: before).moves, "SETUP: the column before the new one no longer moves from the close")
        let rest = new.frame.minX - before.frame.maxX
        var showed = false, lined = false
        for frame in 0..<40 {
            // The raw size: CGRect's width and minX standardize a size below zero.
            let time = Double(frame) * Self.dt, at = Self.drawn(new, at: time, now: now), room = at.size.width, shows = Self.opacity(new, at: time, now: now) > 0
            if room < -0.5 { #expect(!shows, "\(time) s into the move the new column shows with \(room) pt of room") }
            if room > 0.5 { #expect(shows, "\(time) s into the move the new column has \(room) pt of room and shows nothing") }
            let misses = Self.newLineMisses(on: screen, before: lines, new: new, at: time, now: now)
            lined = lined || !misses.isEmpty
            #expect(misses.allSatisfy { abs($0) < 1 }, "\(time) s into the move a new line is off the new column's edge by \(misses) pt")
            guard shows else { continue }
            showed = true
            let gap = at.origin.x - Self.drawn(before, at: time, now: now).maxX
            #expect(gap > -1 && gap < rest + 1, "\(time) s into the move the new column is \(gap) pt from the column before it (at rest \(rest))")
        }
        #expect(showed, "the new column shows in no frame of its move")
        #expect(lined, "SETUP: the new column came with no new line on its edge")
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
