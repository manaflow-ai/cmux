import AppKit
import CmuxNextDesign
import CmuxNextTestSupport
@testable import CmuxNextLayout
import QuartzCore
import Testing

/// `PaneCommitMotionTests` under padded panes (`layout.paneSeparation` borders or cards): a pane that grows in a move
/// keeps its padding, its outline and its content edge together in every frame.
///
/// A pane's content has its final size from the frame that shows the change, inside a clip that is the pane's rect
/// less the padding. The pane's layer moves from its old rect to its new one, and so do its ring's layers (its outline).
/// The clip did not: at its final frame it is larger than the moving pane, so only the pane's square edge cut the
/// content, a padding past the outline. A zoom (Cmd-Shift-Enter) in bordered mode showed the outline a padding inside the
/// edge of the content that grew over the other panes (Aziz, 2026-12-01: "in bordered mode the divider doesnt move with
/// the edge of the full screened pane"). The clip of a pane that grows now has the pane's change of size as its move:
/// at the start, at each quarter and at the end it is the pane's moving rect less the padding, and so is each layer of
/// the outline. Edge-to-edge panes (no padding, no rounding) have a clip that is the pane's rect: it gets no move.
extension PaneCommitMotionTests {
    /// The padding and corner radius of the padded styles here.
    static let padding: CGFloat = 8
    static let radius: CGFloat = 10

    /// A pane style for these rows: `borders` and `cards` pad and round their panes; `dividers` is edge to edge.
    nonisolated static let separations: [PaneSeparation] = [.borders, .cards]

    /// `flush`: a border with no padding (`layout.panePadding` 0): the clip is the pane's rect, rounded.
    static func padded(_ separation: PaneSeparation, flush: Bool = false) -> (LayoutModel) -> Void {
        { model in
            var style = LayoutStyle()
            style.paneSeparation = separation
            style.showsPaneBorder = separation == .borders
            style.panePadding = separation == .dividers || flush ? 0 : padding
            style.paneCornerRadius = separation == .dividers ? 0 : radius
            style.drawsLines = true
            model.followsDesignMetrics = false
            model.baseStyle = style
        }
    }

    /// `before` rests in a harness of `separation`, `after` comes, and the first display frame after it is stepped.
    /// `header`: each pane's content has a tab strip that high and rounds its own content area (``Commit/Chrome``).
    static func padded(_ separation: PaneSeparation, _ before: [LayoutScreen], _ after: [LayoutScreen],
                       focused: PaneID, header: CGFloat = 0, flush: Bool = false) throws -> (harness: Commit.Harness, screen: ScreenContentView) {
        let harness = Commit.Harness(before, focused: focused, holds: false, header: header, configure: padded(separation, flush: flush))
        var begun = false
        defer { if !begun { harness.window.closeAfterTest() } }
        movePanes(harness)
        Commit.rest(harness)
        let screen = try #require(harness.screen, "SETUP: the shown screen has no view")
        try #require(harness.root.context.style.panePadding == (separation == .dividers || flush ? 0 : padding),
                     "SETUP: the screen's style has padding \(harness.root.context.style.panePadding)")
        harness.model.apply(screens: after)
        harness.root.syncWithModel()
        _ = harness.root.advanceFrame(dt)
        begun = true
        return (harness, screen)
    }

    /// The layers of `host`'s ring that trace its content area (its outline, its dim, its focus ring): at rest each one's
    /// frame is the area the clip shows (the test content has no tab strip).
    static func outline(of host: PaneHostView) -> [CALayer] {
        (host.chrome.layer?.sublayers ?? []).filter { !$0.isHidden && Commit.near($0.frame, host.roundedRect) }
    }

    /// Checks that `host`'s clip and each layer of its outline are its moving rect less the padding at the start, at each
    /// quarter and at the end of its move. Returns how many outline layers it checked.
    @discardableResult
    static func expectInsetEdges(of host: PaneHostView, _ name: String) throws -> Int {
        let layer = try #require(host.layer), clip = try #require(host.clipView.layer)
        let pane = move(of: layer), inner = move(of: clip)
        try #require(pane.moves, "SETUP: \(name) has no move")
        #expect(inner.moves, "\(name) grows and its clip has no move: its content shows a padding past its outline at its moving edge")
        #expect(inner.issues.isEmpty, "\(name)'s clip: \(inner.issues)")
        let outline = Self.outline(of: host)
        let moves = outline.map { move(of: $0) }
        for part in [0, 0.25, 0.5, 0.75, 1] as [CGFloat] {
            // In the pane's own coordinates: its bounds at this part, less the padding on each side.
            let size = pane.rect(at: part).size
            let want = CGRect(x: padding, y: padding, width: size.width - 2 * padding, height: size.height - 2 * padding)
            let got = inner.rect(at: part)
            #expect(Commit.near(got, want), "at \(part) of the move \(name)'s clip is \(got), not its pane's rect less the padding: \(want)")
            for (index, ring) in moves.enumerated() {
                let traced = ring.rect(at: part)
                #expect(Commit.near(traced, got),
                        "at \(part) of the move \(name)'s outline layer \(index) is \(traced), not where its clip cuts the content: \(got)")
            }
        }
        return outline.count
    }

    /// A zoom in a padded style: the pane that zooms grows over the others with its content edge, its corners and its
    /// outline together, and its padding clear on every side; the frame that ends the motion takes the clip's move away
    /// with the pane's, the clip at its rest frame.
    @Test(arguments: separations)
    func aPaddedZoomsContentEdgeGoesWithItsOutline(_ separation: PaneSeparation) throws {
        let (harness, screen) = try Self.padded(separation, Zoom.screens(), Zoom.screens(zoomedOn: "p4"), focused: "p4")
        defer { harness.window.closeAfterTest() }
        let host = try #require(Self.hosts(of: screen)["p4"], "the pane that zooms does not show")
        let traced = try Self.expectInsetEdges(of: host, "the pane that zooms")
        if separation == .borders { #expect(traced > 0, "SETUP: no layer of the pane's ring traces its content area") }
        _ = Self.toTheEnd(harness, screen)
        let clip = try #require(host.clipView.layer)
        #expect((clip.animationKeys() ?? []).isEmpty, "the motion ended and the clip still moves: \(clip.animationKeys() ?? [])")
        let rest = CGRect(x: Self.padding, y: Self.padding, width: host.bounds.width - 2 * Self.padding,
                          height: host.bounds.height - 2 * Self.padding)
        #expect(Commit.near(host.clipView.frame, rest), "the zoom rests with the clip at \(host.clipView.frame), not \(rest)")
    }

    /// A close in a padded style: the neighbour that takes the closed pane's room grows with its content edge and its
    /// outline together.
    @Test(arguments: separations)
    func aPaddedClosesGrowingNeighbourKeepsItsPadding(_ separation: PaneSeparation) throws {
        let (before, after) = Commit.layouts(of: Commit.Change(name: "close", holds: false))
        let (harness, screen) = try Self.padded(separation, before, after, focused: Commit.left)
        defer { harness.window.closeAfterTest() }
        let host = try #require(Self.hosts(of: screen)[Commit.left], "the pane that grows does not show")
        try Self.expectInsetEdges(of: host, "the pane that grows")
    }

    /// A split in a padded style: the pane that comes keeps its padding from the first frame of its opening. Its clip and
    /// each layer of its outline are its moving rect less the padding at the start, at each quarter and at the end. The
    /// clip lost no more than its own width while the outline lost the pane's, so for the first half of the opening the
    /// content showed to the pane's square edge, a padding past the outline (Aziz, 2026-12-02: "we need to make it lines
    /// up the whole time"). Narrower than nothing at the start, each of them shows nothing until its size is zero, and
    /// shows from then on (``expectHiddenUntilItHasRoom(_:_:)``). The pane that gives the room gets smaller with its
    /// content already at its new size inside its clip, which does not move.
    @Test(arguments: separations, ["split right", "split down"])
    func aPaddedSplitsNewPaneKeepsItsPaddingFromItsFirstFrame(_ separation: PaneSeparation, _ split: String) throws {
        let (before, after) = Commit.layouts(of: Commit.Change(name: split, holds: false))
        let (harness, screen) = try Self.padded(separation, before, after, focused: Commit.left)
        defer { harness.window.closeAfterTest() }
        let hosts = Self.hosts(of: screen)
        let coming = try #require(hosts[Commit.added], "the pane that comes does not show"), giving = try #require(hosts[Commit.left])
        let traced = try Self.expectInsetEdges(of: coming, "the pane that comes")
        if separation == .borders { #expect(traced > 0, "SETUP: no layer of the new pane's ring traces its content area") }
        let clip = try #require(coming.clipView.layer)
        try #require(Self.move(of: clip).start.size.width < 0 || Self.move(of: clip).start.size.height < 0,
                     "SETUP: the new pane's clip starts with room: \(Self.move(of: clip).start)")
        try Self.expectHiddenUntilItHasRoom(clip, "the new pane's clip")
        for (index, layer) in Self.outline(of: coming).enumerated() { try Self.expectHiddenUntilItHasRoom(layer, "the new pane's outline layer \(index)") }
        let shrinking = try #require(giving.clipView.layer)
        #expect(!Self.move(of: shrinking).moves, "the pane that gets smaller moves its clip: its content is already at its new size")
        #expect(!Self.hides(shrinking), "the pane that gets smaller hides its clip in its move")
    }

    /// The additive opacity steps of this motion on `layer`.
    static func gates(on layer: CALayer) -> [CAKeyframeAnimation] {
        (layer.animationKeys() ?? []).compactMap { layer.animation(forKey: $0) as? CAKeyframeAnimation }.filter { $0.keyPath == "opacity" }
    }

    /// Whether a move hides `layer` for a part of its time.
    static func hides(_ layer: CALayer) -> Bool { !gates(on: layer).isEmpty }

    /// Checks that `layer`, which its move starts with less than no room, shows nothing until its size is zero and shows
    /// from then on: one additive step of its opacity, -1 then 0, as long as its move, that ends the hiding no earlier
    /// than the spring gives the layer a size of zero and no later than a millisecond after. A layer that its move
    /// starts with room has no such step.
    static func expectHiddenUntilItHasRoom(_ layer: CALayer, _ name: String) throws {
        let move = Self.move(of: layer), gates = Self.gates(on: layer)
        guard move.start.size.width < 0 || move.start.size.height < 0 else {
            #expect(gates.isEmpty, "\(name) starts with room, \(move.start.size), and still hides")
            return
        }
        try #require(gates.count == 1, "\(name) starts \(move.start.size), a frame with a size below zero, and has \(gates.count) steps that hide it")
        let gate = gates[0]
        let values = (gate.values as? [NSNumber])?.map(\.doubleValue), times = gate.keyTimes?.map(\.doubleValue) ?? []
        #expect(gate.isAdditive && gate.calculationMode == .discrete && values == [-1, 0] && times.count == 3,
                "\(name)'s step is no additive discrete -1 then 0: \(String(describing: values)) at \(times)")
        let spring = try #require(move.animations.first { $0.keyPath == "bounds.size" } as? CASpringAnimation, "SETUP: \(name)'s size has no spring")
        #expect(abs(gate.duration - spring.duration) < 1e-9 && gate.beginTime == spring.beginTime,
                "\(name)'s step runs \(gate.duration) s from \(gate.beginTime), its move \(spring.duration) s from \(spring.beginTime)")
        let omega = spring.stiffness.squareRoot()
        try #require(Self.hasNoBounce(spring) && abs(spring.damping - 2 * omega) < 1e-6, "SETUP: the split's spring is not critically damped")
        // The layer's size `t` seconds into its move: a critically damped spring from rest has (1 + wt) e^(-wt) of its way left.
        func size(at t: Double) -> CGSize {
            let left = CGFloat((1 + omega * t) * exp(-omega * t))
            return CGSize(width: move.end.size.width + (move.start.size.width - move.end.size.width) * left,
                          height: move.end.size.height + (move.start.size.height - move.end.size.height) * left)
        }
        try #require(times.count == 3)
        let shows = times[1] * gate.duration
        let then = size(at: shows), just = size(at: max(0, shows - 0.001))
        #expect(min(then.width, then.height) > -0.5, "\(name) shows \(shows) s into its move, when its size is \(then)")
        #expect(min(just.width, just.height) < 0, "\(name) shows only \(shows) s into its move; a millisecond before, its size was \(just)")
    }

    /// A border with no padding, around content that leaves its rounding to the clip (this harness's plain view; the
    /// app's pane content rounds its own content area): the clip is the pane's rect but rounded, so its corners were at
    /// the zoom's end rect, out of sight under the pane's square edge, until the motion ended. The clip now goes with the
    /// pane's edge, its rounded corners with it, at the start, at each quarter and at the end of the move.
    @Test func anUnpaddedRoundedZoomsClipGoesWithThePane() throws {
        let harness = Commit.Harness(Zoom.screens(), focused: "p4", holds: false, configure: Self.padded(.borders, flush: true))
        defer { harness.window.closeAfterTest() }
        Self.movePanes(harness)
        Commit.rest(harness)
        let screen = try #require(harness.screen, "SETUP: the shown screen has no view")
        try #require(harness.root.context.style.panePadding == 0, "SETUP: the screen's style has padding \(harness.root.context.style.panePadding)")
        harness.model.apply(screens: Zoom.screens(zoomedOn: "p4"))
        harness.root.syncWithModel()
        _ = harness.root.advanceFrame(Self.dt)
        let host = try #require(Self.hosts(of: screen)["p4"], "the pane that zooms does not show")
        let layer = try #require(host.layer), clip = try #require(host.clipView.layer)
        try #require(Commit.near(host.clipView.frame, host.bounds), "SETUP: an unpadded pane's clip is not its rect: \(host.clipView.frame)")
        try #require(clip.cornerRadius > 0, "SETUP: the unpadded bordered pane's clip is not rounded")
        let pane = Self.move(of: layer), inner = Self.move(of: clip)
        try #require(pane.moves, "SETUP: the pane that zooms has no move")
        #expect(inner.moves, "the rounded clip of an unpadded pane that grows has no move: its corners stay at the zoom's end")
        for part in [0, 0.25, 0.5, 0.75, 1] as [CGFloat] {
            let want = CGRect(origin: .zero, size: pane.rect(at: part).size), got = inner.rect(at: part)
            #expect(Commit.near(got, want), "at \(part) of the move the clip is \(got), not the pane's moving rect \(want)")
        }
    }

    /// Edge-to-edge panes: the clip is the pane's rect, so a zoom's pane moves its own layer and its clip gets no move.
    @Test func anEdgeToEdgeZoomsClipGetsNoMove() throws {
        let (harness, screen) = try Self.padded(.dividers, Zoom.screens(), Zoom.screens(zoomedOn: "p4"), focused: "p4")
        defer { harness.window.closeAfterTest() }
        let host = try #require(Self.hosts(of: screen)["p4"], "the pane that zooms does not show")
        let hostLayer = try #require(host.layer)
        try #require(Self.move(of: hostLayer).moves, "SETUP: the pane that zooms has no move")
        #expect(Commit.near(host.clipView.frame, host.bounds), "SETUP: an edge-to-edge pane's clip is not its rect: \(host.clipView.frame)")
        #expect(!Self.move(of: try #require(host.clipView.layer)).moves, "an edge-to-edge pane's clip got a move of its own")
    }
}
