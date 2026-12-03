import AppKit
import CmuxNextDesign
import CmuxNextTestSupport
@testable import CmuxNextLayout
import QuartzCore
import Testing

/// `PaneCommitMotionTests` for a moving clip's corners and for what it cuts (issue 72952, items 1 and 3).
///
/// - The app's pane content rounds its own content area below its tab strip (`PaneContentChrome`), and the clip stays
///   square. A pane that grows (a zoom, a close's neighbour, a split's new pane) has its content at its final size, so
///   the content's rounded corners were at the final rect, and the square moving clip cut the content with wedges about
///   3 pt deep past the outline's rounded corners for the length of the motion. The moving clip now has a mask that is
///   the content's shape at rest: its content area rounded as the content rounds it, the tab strip square. Each part
///   goes with the clip, so at the start, at each quarter and at the end the rounded area is where the outline is.
/// - An unzoom's last frame showed in its host, cut only by the host's square edge, a padding outside the shrinking
///   outline at the moving edges. It now shows in the clip, which moves with the pane, its inset and its corners, over
///   the ground strips beside the content, which are in the clip too.
extension PaneCommitMotionTests {
    /// The tab strip of the content here.
    nonisolated static let stripHeight: CGFloat = 28

    /// The moves of the separations and acts here: where the pane that grows starts and ends.
    nonisolated static let growingActs = ["zoom", "close", "split right"]

    /// `act` in a padded `separation` (or, `flush`, a border with no padding) with content that rounds itself: the
    /// harness, its screen and the pane that grows.
    static func growing(_ act: String, _ separation: PaneSeparation, flush: Bool = false) throws
        -> (harness: Commit.Harness, screen: ScreenContentView, host: PaneHostView) {
        let (before, after, focused, pane): ([LayoutScreen], [LayoutScreen], PaneID, PaneID)
        if act == "zoom" {
            (before, after, focused, pane) = (Zoom.screens(), Zoom.screens(zoomedOn: "p4"), "p4", "p4")
        } else {
            let layouts = Commit.layouts(of: Commit.Change(name: act, holds: false))
            (before, after, focused) = (layouts.0, layouts.1, Commit.left)
            pane = act == "close" ? Commit.left : Commit.added
        }
        let (harness, screen) = try Self.padded(separation, before, after, focused: focused, header: stripHeight, flush: flush)
        guard let host = Self.hosts(of: screen)[pane] else {
            harness.window.closeAfterTest()
            throw SetupError("the pane that grows in the \(act) does not show")
        }
        return (harness, screen, host)
    }

    struct SetupError: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    /// Checks that `host`'s moving clip has a mask whose rounded part is its content area, rounded as its content rounds
    /// it, at the clip's moving rect less the strip, at the start, each quarter and the end; that the strip's part is
    /// the strip at the clip's moving width; and that each layer of the outline is that rounded area.
    static func expectRoundedMovingClip(of host: PaneHostView, _ name: String) throws {
        let content = try #require(host.content as? Commit.Chrome, "SETUP: \(name)'s content does not round itself")
        try #require(content.radius > 0.5, "SETUP: \(name)'s content rounds its area with \(content.radius)")
        let clip = try #require(host.clipView.layer)
        try #require(clip.cornerRadius == 0, "SETUP: \(name)'s clip rounds itself: \(clip.cornerRadius)")
        let inner = Self.move(of: clip)
        #expect(inner.moves, "\(name)'s clip has no move: its content's edge is not its outline's")
        let mask = try #require(clip.mask, "\(name)'s moving clip has no mask: its square corners cut the content past the outline's rounded corners")
        let parts = (mask.sublayers ?? []).filter { !$0.isHidden }
        let area = try #require(parts.first { $0.cornerRadius > 0 }, "no part of \(name)'s clip mask is rounded")
        #expect(abs(area.cornerRadius - content.radius) < 0.01, "\(name)'s mask rounds with \(area.cornerRadius), its content with \(content.radius)")
        let strip = parts.first { $0 !== area && abs($0.bounds.height - stripHeight) < 0.01 }
        #expect(strip != nil, "\(name)'s clip mask has no square part for its strip: \(parts.map(\.frame))")
        let rounded = Self.move(of: area), band = strip.map { Self.move(of: $0) }
        let outline = Self.outline(of: host).map { Self.move(of: $0) }
        for part in [0, 0.25, 0.5, 0.75, 1] as [CGFloat] {
            let cut = inner.rect(at: part)
            let want = CGRect(x: 0, y: stripHeight, width: cut.size.width, height: cut.size.height - stripHeight)
            let got = rounded.rect(at: part)
            #expect(Commit.near(got, want), "at \(part) of the move \(name)'s rounded mask is \(got), not its clip's rect \(cut) less its strip: \(want)")
            if let band {
                let row = CGRect(x: 0, y: 0, width: cut.size.width, height: stripHeight)
                #expect(Commit.near(band.rect(at: part), row), "at \(part) of the move \(name)'s strip in the mask is \(band.rect(at: part)), not \(row)")
            }
            let inHost = got.offsetBy(dx: cut.origin.x, dy: cut.origin.y)
            for (index, ring) in outline.enumerated() {
                #expect(Commit.near(ring.rect(at: part), inHost),
                        "at \(part) of the move \(name)'s outline layer \(index) is \(ring.rect(at: part)), its rounded content edge \(inHost)")
            }
        }
    }

    /// A pane that grows in a padded style, with content that rounds itself below its tabs: its content's corners are
    /// rounded with the outline's in every frame of the motion, and the clip has no mask at the motion's end.
    @Test(arguments: separations, growingActs)
    func aGrowingPanesContentIsRoundedWithItsOutline(_ separation: PaneSeparation, _ act: String) throws {
        let (harness, screen, host) = try Self.growing(act, separation)
        defer { harness.window.closeAfterTest() }
        let name = "the pane that grows in the \(act)"
        if separation == .borders { #expect(!Self.outline(of: host).isEmpty, "SETUP: no layer of \(name)'s ring traces its content area") }
        try Self.expectRoundedMovingClip(of: host, name)
        _ = Self.toTheEnd(harness, screen)
        let clip = try #require(host.clipView.layer)
        #expect(clip.mask == nil, "the motion ended and \(name)'s clip still has a mask: \(String(describing: clip.mask))")
        #expect((clip.animationKeys() ?? []).isEmpty, "the motion ended and \(name)'s clip still moves: \(clip.animationKeys() ?? [])")
    }

    /// A border with no padding: the clip is the pane's rect, and the content rounds itself. The clip of a pane that
    /// grows moves with the pane and rounds its moving corners: the pane's square edge cut them before.
    @Test func anUnpaddedBordersGrowingContentIsRoundedWithItsOutline() throws {
        let (harness, screen, host) = try Self.growing("zoom", .borders, flush: true)
        defer { harness.window.closeAfterTest() }
        try #require(Commit.near(host.clipView.frame, host.bounds), "SETUP: an unpadded pane's clip is not its rect: \(host.clipView.frame)")
        try Self.expectRoundedMovingClip(of: host, "the unpadded pane that zooms")
        _ = Self.toTheEnd(harness, screen)
        #expect(host.clipView.layer?.mask == nil, "the motion ended and the clip still has a mask")
    }

    /// An unzoom in a padded style: the pane's last frame shows in its clip, which closes with the pane, its padding and
    /// its corners, not in its host, whose square edge cut it a padding outside the outline. With content that rounds
    /// itself, the clip's moving corners are rounded too. The motion's end takes the last frame and the mask away.
    @Test(arguments: separations, [0, stripHeight])
    func aPaddedUnzoomsLastFrameIsCutByItsMovingClip(_ separation: PaneSeparation, _ header: CGFloat) throws {
        let harness = Commit.Harness(Zoom.screens(), focused: "p4", holds: false, header: header, configure: Self.padded(separation))
        defer { harness.window.closeAfterTest() }
        Self.movePanes(harness)
        Commit.rest(harness)
        harness.model.apply(screens: Zoom.screens(zoomedOn: "p4"))
        harness.root.syncWithModel()
        Commit.rest(harness)
        let screen = try #require(harness.screen, "SETUP: the shown screen has no view")
        let host = try #require(harness.root.context.hosts["p4"], "SETUP: the zoomed pane has no host")
        let content = try #require(harness.provider.contents["p4"], "SETUP: the zoomed pane has no content")
        try #require(!Self.inFlight(screen), "SETUP: the zoom does not rest")
        let area = PaneContentAreaView(frame: content.bounds), picture = Picture(frame: content.bounds)
        area.autoresizingMask = [.width, .height]
        picture.autoresizingMask = [.width, .height]
        // The pane's ground (`paneGroundColor`: the view that fills its content area): the pane shows it in strips beside
        // its content while it gets smaller. The area paints its own layer itself, so the picture gives it.
        picture.wantsLayer = true
        picture.layer?.backgroundColor = NSColor.systemTeal.cgColor
        area.addSubview(picture)
        content.addSubview(area)
        harness.model.apply(screens: Zoom.screens())
        harness.root.syncWithModel()
        _ = harness.root.advanceFrame(Self.dt)

        let last = try #require(Self.lastFrames(on: screen).first, "SETUP: the unzoom shows no last frame")
        #expect(last.isDescendant(of: host.clipView), "the unzoom's last frame is in \(String(describing: last.superview)), not in its pane's clip: the host's square edge cuts it")
        let layer = try #require(host.layer), clip = try #require(host.clipView.layer)
        let pane = Self.move(of: layer), inner = Self.move(of: clip)
        try #require(pane.moves, "SETUP: the pane that unzooms has no move")
        #expect(inner.moves, "the clip of the pane that unzooms has no move: it cuts the last frame at its small rect from the first frame")
        for part in [0, 0.25, 0.5, 0.75, 1] as [CGFloat] {
            let size = pane.rect(at: part).size
            let want = CGRect(x: Self.padding, y: Self.padding, width: size.width - 2 * Self.padding, height: size.height - 2 * Self.padding)
            #expect(Commit.near(inner.rect(at: part), want), "at \(part) of the unzoom its clip is \(inner.rect(at: part)), not its pane's rect less the padding: \(want)")
        }
        // The ground strips beside the content are in the clip, under the last frame: on the host's layer they drew over
        // the clip, over the last frame, square to the host's edge.
        try #require(host.content.paneGroundColor != nil, "SETUP: the unzoom's content has no ground")
        let grounds = ((layer.sublayers ?? []) + (clip.sublayers ?? [])).filter { $0.name == PaneCommitMotion.groundName }
        try #require(!grounds.isEmpty, "SETUP: the unzoom shows no ground beside its content")
        let over = grounds.filter { $0.superlayer !== clip || $0.zPosition >= (last.layer?.zPosition ?? 0) }
        #expect(over.isEmpty, "\(over.count) ground strips draw over the unzoom's last frame or outside its clip: \(over.map(\.frame))")
        if header > 0 {
            try Self.expectRoundedMovingClip(of: host, "the pane that unzooms")
        } else {
            #expect(clip.cornerRadius > 0, "the clip of a pane whose content leaves its rounding to it is square")
        }
        _ = Self.toTheEnd(harness, screen)
        #expect(Self.lastFrames(on: screen).isEmpty && last.superview == nil, "the motion ended and the last frame still shows")
        #expect(clip.mask == nil && (clip.animationKeys() ?? []).isEmpty, "the motion ended and the clip still has a mask or a move")
    }
}
