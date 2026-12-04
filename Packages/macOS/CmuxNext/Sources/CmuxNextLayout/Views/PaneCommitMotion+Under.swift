import AppKit
import CmuxNextDesign

/// The panes under a moving pane show only outside it: a zoom's covered panes, an unzoom's panes that come back, and
/// a close's panes that its one growing neighbour takes the room of.
extension PaneCommitMotion {
    /// Each pane in `under` (under the pane of `change`) shows only outside that pane's rect until the motion's end:
    /// a mask on its clip (``PaneHoleMaskLayer``) whose hole goes with the pane on `token`. A moving pane whose ground is
    /// clear hides nothing under it, so the panes under it showed through it (a browser page through a docked Home in
    /// a glass window). A pane cut by an earlier act keeps its mask and its moves, and this move adds to them; a pane
    /// that is under no moving pane now loses its cut. The caller disables implicit actions.
    func cut(_ under: [PaneHostView], by change: Change, _ token: MotionSpring) {
        let ids = Set(under.map(ObjectIdentifier.init))
        for (id, host) in cuts where !ids.contains(id) { Self.uncut(host) }
        cuts = cuts.filter { ids.contains($0.key) }
        guard let screen = change.host.superview else { return }
        for host in under {
            guard let clip = host.clipView.layer else { continue }
            let mask = (clip.mask as? PaneHoleMaskLayer) ?? PaneHoleMaskLayer()
            // The mask's coordinates: the clip's, less its bounds origin.
            let shift = host.clipView.convert(CGPoint.zero, from: screen)
            func local(_ rect: CGRect) -> CGRect {
                rect.offsetBy(dx: shift.x - clip.bounds.minX, dy: shift.y - clip.bounds.minY)
            }
            let hole = local(change.new), old = local(change.old)
            mask.place(clip.bounds, hole: hole, from: old)
            if clip.mask !== mask { clip.mask = mask }
            cuts[ObjectIdentifier(host)] = host
            mask.moveHole(from: old) { part, origin, size in move(part, token, origin: origin, size: size) }
        }
    }

    /// Each pane under a moving pane shows whole again: the motion ends.
    func uncutAll() {
        for host in cuts.values { Self.uncut(host) }
        cuts = [:]
    }

    private static func uncut(_ host: PaneHostView) {
        guard let clip = host.clipView.layer, clip.mask is PaneHoleMaskLayer else { return }
        clip.mask = nil
    }

    /// A probe's note while `debug.motion` records, for each frame tick of a move with one pane over others (a zoom, an
    /// unzoom, a close with one growing neighbour): each picture of pane content that shows, as the render server
    /// shows it now, in the screen's points. `layout.pictures: PANE live|last X Y W H z Z [hole X Y W H]; ...`.
    /// `live` is a pane's content (its last-frame giver, else its clip), `last` an unzoom's last frame; a content that a
    /// last frame covers is not listed; `hole` is where a pane under the moving one does not show. A bench asserts that
    /// two pictures meet only inside the hole of the lower one: at most one picture at each point.
    func notePictures() {
        guard let screen = (raised?.host ?? cuts.values.first)?.superview else { return }
        var pictures: [String] = []
        for case let host as PaneHostView in screen.subviews where !host.isHidden {
            guard let layer = host.layer, let clip = host.clipView.layer, Self.shows(layer) else { continue }
            let at = Self.presented(layer).frame
            let shown = Self.presented(clip).frame.offsetBy(dx: at.minX, dy: at.minY)
            var place = " z \(Int(layer.zPosition))"
            if let parts = (clip.mask as? PaneHoleMaskLayer)?.sublayers, parts.count == 4 {
                // The parts are above, below, left and right of the hole, in the clip's coordinates less its bounds origin.
                let edge = parts.map { Self.presented($0).frame }
                let hole = CGRect(x: edge[2].maxX, y: edge[0].maxY, width: edge[3].minX - edge[2].maxX, height: edge[1].minY - edge[0].maxY)
                place += " hole " + Self.text(hole.offsetBy(dx: shown.minX, dy: shown.minY))
            }
            let giver = host.content.paneCommitMotionLastFrameGiver
            if (giver?.layer).map({ Self.shows($0) }) ?? true {
                let live = giver.map { host.convert($0.bounds, from: $0).offsetBy(dx: at.minX, dy: at.minY) } ?? shown
                pictures.append("\(host.pane.rawValue) live \(Self.text(live.intersection(shown)))\(place)")
            }
            if let last = lastFrame, last.superview === host.clipView, let picture = last.layer, Self.shows(picture) {
                pictures.append("\(host.pane.rawValue) last \(Self.text(last.frame.offsetBy(dx: shown.minX, dy: shown.minY).intersection(shown)))\(place)")
            }
        }
        MotionTrace.note("layout.pictures: " + pictures.joined(separator: "; "))
    }

    private static func presented(_ layer: CALayer) -> CALayer { layer.presentation() ?? layer }
    private static func shows(_ layer: CALayer) -> Bool { !layer.isHidden && presented(layer).opacity > 0.01 }
    private static func text(_ rect: CGRect) -> String {
        rect.isNull ? "none" : String(format: "%.1f %.1f %.1f %.1f", rect.minX, rect.minY, rect.width, rect.height)
    }
}
