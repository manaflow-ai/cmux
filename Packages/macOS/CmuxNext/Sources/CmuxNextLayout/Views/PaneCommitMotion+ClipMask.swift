import AppKit
import CmuxNextDesign

/// The rounded corners of a moving clip whose content rounds itself.
///
/// The app's pane content rounds its own content area (`PaneContentChrome`, ``PaneHostView/contentRoundsItselfWith``):
/// the clip is square, so the tab strip above the area keeps square corners. A clip that moves (a zoom's pane, a close's
/// neighbour, a split's new pane, held content, an unzoom's last frame) has its content at another size than its
/// moving rect, so the content's own rounded corners are not at the moving edge: the square clip cut the content there,
/// and wedges about 3 pt deep showed past the outline's rounded corners for the length of the motion (issue 72952,
/// item 1). For the motion the clip has a mask that is the shape the content has at rest: its rounded content area
/// and, square, the bands of its tabs (a strip on top or at the bottom, a list on the leading edge). Each part of the
/// mask gets the clip's move, so in every frame the area is rounded at the clip's moving rect, where the outline is.
/// ``finish()`` takes the mask away with the moves.
extension PaneCommitMotion {
    /// The name of the mask that rounds a moving clip.
    static let clipMaskName = "pane.commit.clipMask"

    /// Puts the mask on `change`'s clip, which has the pane's change of size as its move from this act
    /// (``moveClip(of:_:showsOldPicture:)``), and gives each of its parts that move. A mask from an act before takes this
    /// act's rest rects and adds this move to the one it has, as the clip does.
    func roundMovingClip(of change: Change, _ token: MotionSpring) {
        let host = change.host, radius = host.contentRoundsItselfWith
        guard radius >= 0.5, let clip = host.clipView.layer else { return }
        let mask: CALayer
        if let had = clip.mask {
            // Another mask is not this motion's to replace.
            guard had.name == Self.clipMaskName else { return }
            mask = had
        } else {
            mask = CALayer()
            mask.name = Self.clipMaskName
            for _ in 0..<4 {
                let part = CALayer()
                part.backgroundColor = NSColor.black.cgColor // a mask reads alpha only
                mask.addSublayer(part)
            }
            clip.mask = mask
            clipMasks.append(clip)
        }
        guard let parts = mask.sublayers, parts.count == 4 else { return }
        // The mask's coordinates: the clip's, less its bounds origin (as `PaneHoleMaskLayer`'s).
        let origin = host.clipView.bounds.origin, bounds = CGRect(origin: .zero, size: host.clipView.bounds.size)
        let area = host.clipView.convert(host.roundedRect, from: host).offsetBy(dx: -origin.x, dy: -origin.y)
        let top = max(0, area.minY - bounds.minY), bottom = max(0, bounds.maxY - area.maxY), leading = max(0, area.minX - bounds.minX)
        mask.frame = bounds
        // The content area, rounded as the content rounds it, and the bands of its tabs, square.
        let rects = [area, CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: top),
                     CGRect(x: bounds.minX, y: area.maxY, width: bounds.width, height: bottom),
                     CGRect(x: bounds.minX, y: area.minY, width: leading, height: area.height)]
        for (part, rect) in zip(parts, rects) {
            part.frame = rect
            part.isHidden = rect.width <= 0 || rect.height <= 0
        }
        parts[0].cornerRadius = radius
        parts[0].cornerCurve = .circular
        // Each part's edges that are on the clip's moving edges go with them: the area's and the strip's trailing and
        // bottom edges, a bottom strip's top edge with the area's bottom, a list's bottom edge.
        let size = change.size
        move(parts[0], token, origin: .zero, size: size)
        move(parts[1], token, origin: .zero, size: CGSize(width: size.width, height: 0))
        move(parts[2], token, origin: CGPoint(x: 0, y: size.height), size: CGSize(width: size.width, height: 0))
        move(parts[3], token, origin: .zero, size: CGSize(width: 0, height: size.height))
    }

    /// The clips' masks go at the motion's end: at rest the content rounds itself.
    func unmaskClips() {
        for clip in clipMasks where clip.mask?.name == Self.clipMaskName { clip.mask = nil }
        clipMasks = []
    }
}
