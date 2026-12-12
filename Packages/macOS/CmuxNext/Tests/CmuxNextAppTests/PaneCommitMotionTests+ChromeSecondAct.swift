import AppKit
import CmuxNextDesign
import CmuxNextTestSupport
@testable import CmuxNextLayout
import QuartzCore
import Testing

/// `PaneCommitMotionTests`, an unzoom in a zoom's motion: the ring, border and dim of each pane that comes back show
/// only outside the pane that closes over it, at every moment of both moves.
///
/// A zoom takes every chrome mask away, so the unzoom's chrome masks are new, while the pane that closes still goes on
/// with the rest of the zoom. Before, the hole of such a mask had the unzoom's move only: it started at the screen's
/// size while the pane started where the zoom had got to, so the ring of a pane that came back was cut away in a strip
/// that no pane covered (about 650 pt wide in the unzoom's first frame, about 250 pt 50 ms later).
///
/// The one-picture oracle reads pane content only (the masks on each clip). This reads the chrome masks the same way:
/// each animation at its act's time, on its own spring (``frame(of:at:)``).
extension PaneCommitMotionTests {
    /// The hole of each hole mask on `host`'s ring at `mix`, in the screen's coordinates, with the pane that cuts it.
    /// The ring lies over its host in the overlay plane: its origin is the host's, plus what a move of the ring adds.
    static func chromeHoles(of host: PaneHostView, at mix: [String: Double]) -> [(cutter: ObjectIdentifier?, rect: CGRect)] {
        guard let ring = host.chrome.layer else { return [] }
        let (masks, origin) = holeMasks(of: ring)
        let shown = frame(of: ring, at: mix)
        let base = CGPoint(x: host.frame.minX + shown.minX - ring.frame.minX + origin.x, y: host.frame.minY + shown.minY - ring.frame.minY + origin.y)
        return masks.compactMap { mask in
            guard let parts = mask.sublayers, parts.count == 4 else { return nil }
            let edge = parts.map { frame(of: $0, at: mix) }
            let hole = CGRect(x: edge[2].maxX, y: edge[0].maxY, width: edge[3].minX - edge[2].maxX, height: edge[1].minY - edge[0].maxY)
            return (cutter: mask.cutterID, rect: hole.offsetBy(dx: base.x, dy: base.y))
        }
    }

    /// A zoom, then the unzoom key three frames into the zoom's move. The frame that shows the unzoom cuts the ring of
    /// each pane that comes back with a hole for the pane that closes. At every moment of both moves that hole is the
    /// pane's rect, each of its moves has the spring and the start of the pane's move in the same act, and the frame that
    /// ends the motion takes every hole and every move of a hole away.
    @Test func anUnzoomInAZoomsMotionCutsEachReturningRingWhereItsPaneIs() throws {
        let zoom = try Self.zooming(frames: 3)
        let harness = zoom.harness, screen = zoom.screen
        defer { harness.window.closeAfterTest() }
        try #require(Self.inFlight(screen), "SETUP: the pane that zooms does not move three frames after the key")
        let host = try #require(harness.root.context.hosts["p4"], "SETUP: the zoomed pane has no host")
        let content = try #require(harness.provider.contents["p4"], "SETUP: the zoomed pane has no content")
        // The content gives a last frame, so the unzoom moves its pane: a pane that gives none unzooms in one frame.
        let area = PaneContentAreaView(frame: content.bounds), picture = Picture(frame: content.bounds)
        area.autoresizingMask = [.width, .height]
        picture.autoresizingMask = [.width, .height]
        picture.wantsLayer = true
        area.addSubview(picture)
        content.addSubview(area)
        // The zoom's commit, as the app makes it before the next key: its moves start at a real time, so the start check
        // below sees a copy of one that does not start with it.
        CATransaction.flush()
        harness.model.apply(screens: Zoom.screens())
        harness.root.syncWithModel()
        _ = harness.root.advanceFrame(Self.dt)
        try #require(zoom.grid.isShown(by: Commit.shown(screen)) && Self.lastFrames(on: screen).count == 1,
                     "SETUP: the unzoom in the zoom's motion does not close its pane under its last frame")
        let layer = try #require(host.layer)
        let acts = Self.acts(on: screen)
        try #require(acts.count == 2, "SETUP: \(acts) in flight: the zoom's move is not under the unzoom's")
        let cutter = ObjectIdentifier(host)
        let rings = (["p1", "p2", "p3"] as [PaneID]).compactMap { harness.root.context.hosts[$0] }
            .filter { other in Self.chromeHoles(of: other, at: [:]).contains { $0.cutter == cutter } }
        try #require(!rings.isEmpty, "SETUP: no ring of a pane that comes back has a hole for the pane that closes")

        // The zoom had three frames of its move when the unzoom came (`zooming(frames:)`, then the unzoom's frame).
        let moments = Self.moments(on: screen, ahead: [3 * Self.dt])
        // The check's own proof: the rest of the zoom moves the pane by more than the tolerance, so a hole with the
        // unzoom's move alone would miss it.
        let seen = moments.contains { moment in
            !Commit.near(Self.frame(of: layer, at: moment), Self.frame(of: layer, at: moment.merging([acts[0]: 10]) { _, ended in ended }))
        }
        #expect(seen, "the rest of the zoom never moves the pane that closes by more than the tolerance: the check could not see a hole that misses it")
        for other in rings {
            var missed: [String] = []
            for moment in moments {
                let pane = Self.frame(of: layer, at: moment)
                for hole in Self.chromeHoles(of: other, at: moment) where hole.cutter == cutter && !Commit.near(hole.rect, pane) {
                    let at = moment.sorted { $0.key < $1.key }.map { "\($0.key) at \(Int(($0.value * 1000).rounded())) ms" }
                    missed.append("at \(at) hole \(hole.rect), pane \(pane)")
                }
            }
            #expect(missed.isEmpty, "\(other.pane)'s ring: the hole misses the pane that closes at \(missed.count) of \(moments.count) moments, first \(missed.first ?? "")")
        }

        // Each move of a hole has the spring and the start of the pane's move in its act, in one layer's time.
        let start = { (move: CAAnimation, on: CALayer) in move.beginTime == 0 ? 0 : on.convertTime(move.beginTime, to: nil) }
        // The zoom was committed before the unzoom: its move of the pane has a real start, or the check compares 0 with 0.
        let zoomed = (layer.animationKeys() ?? []).filter { Self.act(of: $0) == acts[0] }.compactMap { layer.animation(forKey: $0) }
        try #require(!zoomed.isEmpty && zoomed.allSatisfy { $0.beginTime != 0 }, "SETUP: the zoom's move of the pane that closes has no start time after its commit: the start check would compare nothing")
        let masks = rings.compactMap { $0.chrome.layer }.flatMap { Self.holeMasks(of: $0).masks }.filter { $0.cutterID == cutter }
        for part in masks.flatMap({ $0.sublayers ?? [] }) {
            for key in part.animationKeys() ?? [] {
                guard let move = part.animation(forKey: key) as? CASpringAnimation, let act = Self.act(of: key) else { continue }
                let own = (layer.animationKeys() ?? []).filter { Self.act(of: $0) == act }.compactMap { layer.animation(forKey: $0) as? CASpringAnimation }.first
                guard let pane = own else {
                    Issue.record("a ring's hole moves in \(act), and the pane that closes does not")
                    continue
                }
                let same = move.mass == pane.mass && move.stiffness == pane.stiffness && move.damping == pane.damping
                    && move.initialVelocity == pane.initialVelocity && abs(move.duration - pane.duration) < 1e-9
                #expect(same && abs(start(move, part) - start(pane, layer)) < 1e-6,
                        "a ring's hole, \(act): spring \(move.stiffness)/\(move.damping), \(move.duration) s from \(start(move, part)); its pane: \(pane.stiffness)/\(pane.damping), \(pane.duration) s from \(start(pane, layer))")
            }
        }

        _ = Self.toTheEnd(harness, screen)
        for other in rings {
            #expect(other.chrome.layer.map { Self.holeMasks(of: $0).masks.isEmpty } ?? true, "after the motion's end \(other.pane)'s ring still has a hole")
        }
        let left = masks.flatMap { ($0.sublayers ?? []).flatMap { $0.animationKeys() ?? [] } }
        #expect(left.isEmpty, "after the motion's end a part of a ring's hole still has a move that the motion did not take away: \(left)")
    }
}
