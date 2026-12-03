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
    static func padded(_ separation: PaneSeparation, _ before: [LayoutScreen], _ after: [LayoutScreen],
                       focused: PaneID) throws -> (harness: Commit.Harness, screen: ScreenContentView) {
        let harness = Commit.Harness(before, focused: focused, holds: false, configure: padded(separation))
        var begun = false
        defer { if !begun { harness.window.closeAfterTest() } }
        movePanes(harness)
        Commit.rest(harness)
        let screen = try #require(harness.screen, "SETUP: the shown screen has no view")
        try #require(harness.root.context.style.panePadding == (separation == .dividers ? 0 : padding),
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

    /// A split in a padded style: the pane that comes starts with no room and its clip with none, never with less; the
    /// pane that gives it its room gets smaller with its content already at its new size inside its clip, which does
    /// not move.
    @Test(arguments: separations)
    func aPaddedSplitsNewPaneStartsWithAnEmptyClip(_ separation: PaneSeparation) throws {
        let (before, after) = Commit.layouts(of: Commit.Change(name: "split right", holds: false))
        let (harness, screen) = try Self.padded(separation, before, after, focused: Commit.left)
        defer { harness.window.closeAfterTest() }
        let hosts = Self.hosts(of: screen)
        let coming = try #require(hosts[Commit.added], "the pane that comes does not show"), giving = try #require(hosts[Commit.left])
        let clip = Self.move(of: try #require(coming.clipView.layer))
        #expect(clip.moves, "the pane that comes has a clip with no move: its content shows past its outline while it opens")
        #expect(clip.start.width >= 0 && clip.start.height >= 0, "the new pane's clip starts with a negative size: \(clip.start)")
        #expect(clip.start.width <= 0.5, "the new pane's clip starts \(clip.start.width) pt wide; its pane starts with no room")
        #expect(Commit.near(clip.end, coming.clipView.frame), "the new pane's clip ends at \(clip.end), not at its frame \(coming.clipView.frame)")
        let shrinking = try #require(giving.clipView.layer)
        #expect(!Self.move(of: shrinking).moves, "the pane that gets smaller moves its clip: its content is already at its new size")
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
