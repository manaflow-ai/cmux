import AppKit
import CmuxNextDesign

/// What a pane's move puts on layers: the moves themselves, the ground beside a pane that gets smaller, the move of
/// a pane's ring, and where a new divider line starts.
extension PaneCommitMotion {
    /// The name of each ground strip's layer.
    static let groundName = "pane.commit.ground"

    /// Adds a move to `layer`: it shows `origin` away from its place and `size` larger than its size, and goes to
    /// both. The animations add to the layer's values, so a move that is already on the layer goes on under this one.
    func move(_ layer: CALayer, _ token: MotionSpring, origin: CGPoint, size: CGSize) {
        let anchor = layer.anchorPoint
        let point = CGPoint(x: origin.x + anchor.x * size.width, y: origin.y + anchor.y * size.height)
        if point != .zero { add("position", from: NSValue(point: point), to: NSValue(point: .zero), on: layer, token) }
        guard size != .zero else { return }
        add("bounds.size", from: NSValue(size: size), to: NSValue(size: .zero), on: layer, token)
        hideUntilItHasRoom(layer, token, size: size)
    }

    /// A layer that a move starts with less than no room shows nothing until the move gives it room. A split's new
    /// pane starts with none, and its clip and the layers of its outline are its rect less its padding: for the first
    /// frames of its opening they are narrower than nothing. They keep that rect in every frame, so their edge is the
    /// pane's edge less the padding from the start; a frame with a size below zero is no frame, so the layer is hidden
    /// to the spring's time at which its size is zero, and shows from then on (`MotionGate.hiddenUntil(_:left:)`).
    func hideUntilItHasRoom(_ layer: CALayer, _ token: MotionSpring, size: CGSize) {
        let rest = layer.bounds.size
        guard rest.width + size.width < 0 || rest.height + size.height < 0 else { return }
        // The part of the move that is left when one side's size is zero: that size is its rest plus the change times
        // the part left. A side that keeps room asks for no wait (1: from the start).
        func left(_ rest: CGFloat, _ change: CGFloat) -> Double { rest + change < 0 ? max(0, Double(rest / -change)) : 1 }
        // Its own key: an unzoom fades the others' rings with `pane.commit.N.opacity` (`closeOver`).
        let key = "pane.commit.\(serial).room"
        layer.add(Motion.panes.hiddenUntil(token, left: min(left(rest.width, size.width), left(rest.height, size.height))), forKey: key)
        moved.append((layer: layer, key: key))
    }

    /// Adds one animation of this motion to `layer`; ``finish()`` takes it away.
    func add(_ keyPath: String, from: NSValue, to: NSValue, on layer: CALayer, _ token: MotionSpring) {
        let animation = Motion.panes.springAnimation(token, keyPath, from: from, to: to)
        animation.isAdditive = true
        let key = "pane.commit.\(serial).\(keyPath)"
        layer.add(animation, forKey: key)
        moved.append((layer: layer, key: key))
    }

    /// A pane that gets smaller has its content at its new size from the frame that shows the change: until the
    /// pane's edge is there, strips of the pane's own ground fill the room beside and below the content, inside the
    /// pane's moving clip, so no pixel of the window's backdrop and none of another pane shows there. A pane that
    /// comes has none (it has no room at its start), and a content that keeps its own old picture needs none.
    ///
    /// A pane whose clip moves (an unzoom's pane under its last frame, a pane whose clip still moves from an act before)
    /// has the strips in its clip, under its content and its last frame (`zPosition` -1): the clip's inset and corners cut
    /// them. On the host's layer they drew over the clip, so over an unzoom's last frame now that it is in the clip, and
    /// square to the host's edge, a padding outside the outline.
    func showGround(beside change: Change) {
        let id = ObjectIdentifier(change.host)
        guard !change.comes, holds[id] == nil, let host = change.host.layer, let color = change.host.content.paneGroundColor else { return }
        let clip = change.host.clipView.layer
        let inClip = clip.map { clip in moved.contains { $0.layer === clip } } ?? false
        let layer = inClip ? clip ?? host : host
        // A second act while the strips show keeps the largest room that the pane showed in this motion.
        let had = grounds[id]?.extent ?? .zero
        let extent = CGSize(width: max(had.width, change.old.width), height: max(had.height, change.old.height))
        // In the host: from the pane's new edges. In the clip (its coordinates less its bounds origin): from the clip's
        // new edges, where the content ends, by as much.
        let new = change.new.size, room = CGSize(width: extent.width - new.width, height: extent.height - new.height)
        let edge = inClip ? change.host.clipView.bounds.size : new
        var rects: [CGRect] = []
        if room.width > 0 {
            rects.append(CGRect(x: edge.width, y: 0, width: room.width, height: edge.height + max(0, room.height)))
        }
        if room.height > 0 {
            rects.append(CGRect(x: 0, y: edge.height, width: edge.width, height: room.height))
        }
        for strip in Self.strips(of: host) + (clip.map(Self.strips(of:)) ?? []) { strip.removeFromSuperlayer() }
        grounds[id] = rects.isEmpty ? nil : (layer: layer, extent: extent)
        for rect in rects {
            let strip = CALayer()
            strip.name = Self.groundName
            strip.backgroundColor = color
            strip.frame = rect
            if inClip {
                strip.zPosition = -1
                layer.insertSublayer(strip, at: 0)
            } else {
                layer.addSublayer(strip)
            }
        }
    }

    /// The ground strips on a pane host's layer.
    static func strips(of layer: CALayer) -> [CALayer] {
        (layer.sublayers ?? []).filter { $0.name == groundName }
    }

    /// The panes that a close took out stay where they show, with no move, under every other view of their screen:
    /// the panes that take their room grow over them. Their rings hide now. ``finish()`` gives each layer its
    /// `zPosition` back, and hides the panes. A pane that a later change took back into the layout gets it back here:
    /// until then it shows no ring (`PaneHostView.hidesRing`), also in the turn of the key that took it back.
    func keepUnder(_ hosts: [PaneHostView]) {
        under.removeAll { entry in
            guard !entry.host.isLeaving else { return false }
            entry.host.layer?.zPosition = entry.z
            return true
        }
        for host in hosts {
            host.chrome.isHidden = true
            guard let layer = host.layer, !under.contains(where: { $0.host === host }) else { continue }
            under.append((host: host, z: layer.zPosition))
            layer.zPosition = Self.underZ
        }
    }

    /// The `zPosition` of a pane host's layer while a move keeps the pane under the others.
    static let underZ: CGFloat = -1

    /// A pane's ring (its border, focus ring and dim, in the layout's overlay plane) gets the pane's move, and each
    /// of its layers the change of size.
    ///
    /// The ring takes its pane's new size first: the root gives the overlay its frame after this pass
    /// (`LayoutRootView+Overlay`), so a new pane's ring and its layers still had their old sizes here (none, for a pane
    /// that comes), and a layer that a move starts narrower than nothing (``hideUntilItHasRoom(_:_:size:)``) read its rest
    /// from them: the outline of a split's new pane stayed hidden for its whole opening. The root sets the same size.
    func moveRing(of change: Change, _ token: MotionSpring) {
        let chrome = change.host.chrome
        guard let ring = chrome.layer else { return }
        if chrome.frame.size != change.host.bounds.size { chrome.setFrameSize(change.host.bounds.size) }
        move(ring, token, origin: change.origin, size: change.size)
        guard change.size != .zero else { return }
        for layer in ring.sublayers ?? [] { move(layer, token, origin: .zero, size: change.size) }
    }

    /// How far a new divider line whose frame is `line` starts from its place: with the edge of the pane of `change`
    /// that the line is on, when that pane comes. Nil: the line is on no moving edge of that pane.
    static func edge(of change: Change, at line: CGRect) -> CGPoint? {
        guard change.comes else { return nil }
        let old = change.old, new = change.new
        let reach = max(4, min(line.width, line.height))
        // The pane opens from where it starts (an edge, or the seam between its neighbours): a line on an edge that
        // moves starts there.
        var offset: CGPoint?
        if old.width == 0, line.height >= line.width, line.minY < new.maxY, line.maxY > new.minY {
            if abs(line.midX - new.minX) <= reach { offset = CGPoint(x: old.minX - new.minX, y: 0) }
            if abs(line.midX - new.maxX) <= reach { offset = CGPoint(x: old.maxX - new.maxX, y: 0) }
        }
        if old.height == 0, line.width >= line.height, line.minX < new.maxX, line.maxX > new.minX {
            if abs(line.midY - new.minY) <= reach { offset = CGPoint(x: 0, y: old.minY - new.minY) }
            if abs(line.midY - new.maxY) <= reach { offset = CGPoint(x: 0, y: old.maxY - new.maxY) }
        }
        return offset.flatMap { abs($0.x) + abs($0.y) > 0.5 ? $0 : nil }
    }
}

extension PaneHostView {
    /// Whether this pane's ring is hidden: the host is hidden, or a move keeps it shown under the other panes
    /// (``PaneCommitMotion/keepUnder(_:)``). A pane that a second key takes back into the layout while a zoom's pane
    /// still moves over it gets its ring in the pass that shows that key's change, not in the key's turn.
    var hidesRing: Bool { isHidden || layer?.zPosition == PaneCommitMotion.underZ }
}
