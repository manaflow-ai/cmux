import AppKit
import CmuxNextDesign

/// The holes in the panes that lie under other panes while panes move: a pane under others shows only where no pane
/// above it is, so each point of the screen shows at most one pane's content, also in a see-through window, where a
/// pane above hides nothing under it.
///
/// A pane under others has one ``PaneHoleMaskLayer`` for each pane above it that its rect meets in the move, each the
/// mask of the one before: the clip shows where every mask is opaque, the complement of the union of the holes. A hole
/// of a moving pane goes with it on the act's spring on the render server; a hole of a pane at its place is at that
/// place from the first frame. A clip that a mask rounds while it moves (`PaneCommitMotion+ClipMask`) keeps that mask
/// first, and the holes hang under it. ``finish()`` takes every hole away (``uncutAll()``).
extension PaneCommitMotion {
    /// Each pane in `under` shows only outside the panes above it until the motion's end: the pane of each change of
    /// `movers` (a hole that goes with it on `token`) and, with `still`, each other pane of the screen that is not under
    /// (a hole at its place). A hole of an act before whose pane still shows stays, with its moves: a pane that a close
    /// took out while it moved still has its own place over the panes that left before it. A pane that is under no pane
    /// now loses its holes. Work: the panes of the screen, for each pane under. The caller disables implicit actions.
    func cut(_ under: [PaneHostView], by movers: [Change], still: Bool, _ token: MotionSpring) {
        let ids = Set(under.map(ObjectIdentifier.init))
        for (id, host) in cuts where !ids.contains(id) { Self.uncut(host) }
        cuts = cuts.filter { ids.contains($0.key) }
        guard let screen = under.first?.superview else { return }
        let shown = screen.subviews.compactMap { $0 as? PaneHostView }.filter { !$0.isHidden && $0.alphaValue > 0 }
        let shownIDs = Set(shown.map(ObjectIdentifier.init)), moving = Set(movers.map { ObjectIdentifier($0.host) })
        // The panes at their place over the panes under: each shown pane that does not move in this act (a close's pane
        // that grows where it is and does not ride shows at its new rect from this frame).
        let placed = still ? shown.filter { !ids.contains(ObjectIdentifier($0)) && !moving.contains(ObjectIdentifier($0)) }
            .compactMap { host in host.layer.map { Change(host: host, old: $0.frame, new: $0.frame) } } : []
        for host in under {
            guard let clip = host.clipView.layer else { continue }
            let area = screen.convert(host.clipView.bounds, from: host.clipView)
            var had: [ObjectIdentifier: PaneHoleMaskLayer] = [:]
            for mask in Self.holes(of: clip) { if let cutter = mask.cutter { had[cutter] = mask } }
            var chain: [(mask: PaneHoleMaskLayer, change: Change?)] = []
            for change in movers + placed where change.host !== host && Self.meets(change, area) {
                let cutter = ObjectIdentifier(change.host), kept = had.removeValue(forKey: cutter)
                let mask = kept ?? PaneHoleMaskLayer()
                mask.cutter = cutter
                // A pane at its place whose hole an act before cut keeps that hole as it is: its move goes on in it.
                chain.append((mask, kept != nil && change.old == change.new ? nil : change))
            }
            for (cutter, mask) in had where shownIDs.contains(cutter) { chain.append((mask, nil)) }
            guard !chain.isEmpty else {
                Self.uncut(host)
                cuts[ObjectIdentifier(host)] = nil
                continue
            }
            // The mask's coordinates: the clip's, less its bounds origin. The first mask sits at the clip's bounds on the
            // clip, or on the clip's rounded mask, whose coordinates are the clip's (`+ClipMask`); each other mask at the
            // origin of the one before.
            let top = clip.mask.flatMap { $0.name == Self.clipMaskName ? $0 : nil } ?? clip
            let shift = host.clipView.convert(CGPoint.zero, from: screen)
            func local(_ rect: CGRect) -> CGRect {
                rect.offsetBy(dx: shift.x - clip.bounds.minX, dy: shift.y - clip.bounds.minY)
            }
            for (index, entry) in chain.enumerated() {
                let frame = index == 0 ? clip.bounds : CGRect(origin: .zero, size: clip.bounds.size)
                guard let change = entry.change else {
                    entry.mask.frame = frame
                    continue
                }
                let hole = local(change.new), old = local(change.old)
                entry.mask.place(frame, hole: hole, from: old)
                entry.mask.moveHole(from: old) { part, origin, size in move(part, token, origin: origin, size: size) }
            }
            let masks = chain.map(\.mask)
            for (mask, next) in zip(masks, masks.dropFirst().map { Optional($0) } + [nil]) where mask.mask !== next { mask.mask = next }
            if top.mask !== masks[0] { top.mask = masks[0] }
            cuts[ObjectIdentifier(host)] = host
        }
    }

    /// Each pane under another pane shows whole again: the motion ends. The one place that takes the holes away at an
    /// end: ``finish()`` runs it, and every end comes there (the time is spent, a change shows in one frame, a cancel).
    func uncutAll() {
        for host in cuts.values { Self.uncut(host) }
        cuts = [:]
    }

    /// The hole masks on `clip`, in their order: under the clip's rounded mask, when it has one.
    static func holes(of clip: CALayer) -> [PaneHoleMaskLayer] {
        var next = clip.mask?.name == clipMaskName ? clip.mask?.mask : clip.mask
        var found: [PaneHoleMaskLayer] = []
        while let hole = next as? PaneHoleMaskLayer {
            found.append(hole)
            next = hole.mask
        }
        return found
    }

    private static func uncut(_ host: PaneHostView) {
        guard let clip = host.clipView.layer else { return }
        if clip.mask is PaneHoleMaskLayer {
            clip.mask = nil
        } else if let round = clip.mask, round.name == clipMaskName, round.mask is PaneHoleMaskLayer {
            round.mask = nil
        }
    }

    /// Whether the pane of `change` is over a part of `area` (the screen's coordinates) at some point of its move. The
    /// moves are springs that do not pass their end, so a pane is inside the union of its old and its new rect.
    private static func meets(_ change: Change, _ area: CGRect) -> Bool {
        let common = change.old.union(change.new).intersection(area)
        return !common.isNull && common.width > 0.5 && common.height > 0.5
    }
}
