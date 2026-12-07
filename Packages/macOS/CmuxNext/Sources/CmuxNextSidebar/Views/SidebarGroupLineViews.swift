import AppKit
import CmuxNextDesign

/// Each open group's members' line (cx-qno.17, cx-q5jw) as one view under
/// the rows. The lines move on the rows' own springs (`RowMotion.animate`:
/// the render server's `.move` spring, from the rows' begin time), so a
/// line's end tracks its group's last row in every frame and never runs past
/// it (cx-ai79); a spring of another kind beside the rows' drifted apart
/// from them.
@MainActor
final class SidebarGroupLineViews {
    /// One update's motion (`update`): the AppKit changes (fades, or every change without motion), the views
    /// to remove when the move ends, the frames to move on the render server's spring, and the fades (`changes`'
    /// opacities) a row move runs on the render server with its rows' (`RowMotion.fade`).
    typealias LineMotion = (changes: () -> Void, leaving: [NSView], springs: [(NSView, NSRect)], fades: [(NSView, CGFloat)])

    private var views: [GroupID: GroupLineView] = [:]
    /// The lines the last `update` showed (a group's fold moves them without a pass over every row).
    private(set) var lines: [SidebarGroupLine] = []
    /// Lines of closed or gone groups while they shrink and fade out.
    private var leavingViews: [NSView] = []

    /// Each shown line (not one fading out) by group: its frame and opacity.
    var shown: [GroupID: (frame: CGRect, alpha: CGFloat)] {
        views.compactMapValues { $0.superview == nil ? nil : ($0.frame, $0.alphaValue) }
    }

    /// The changes that move the lines to `new`, to run inside the rows'
    /// animation block, and the views to remove when it ends. A kept line
    /// moves to its new frame, a new one starts at `start` (the line over
    /// its rows' start frames) so both its ends move with the rows, and a
    /// line whose group closed or left shrinks back up into its header.
    /// `animated`: the changes carry the fades only, and `springs` the frames,
    /// which the caller moves on the rows' render-server spring in the rows'
    /// own transaction (`RowMotion.animate`), so the move's end and the
    /// display's sleep reach the lines too (empty without motion).
    func update(_ new: [SidebarGroupLine], from start: [SidebarGroupLine], in list: NSView, above decorations: NSView, animated: Bool) -> LineMotion {
        lines = new
        var gone = views
        let starts = Dictionary(start.map { ($0.group, $0.frame) }, uniquingKeysWith: { first, _ in first })
        var moves: [(GroupLineView, CGRect)] = []
        for line in new {
            gone[line.group] = nil
            let view = views[line.group] ?? {
                let view = GroupLineView()
                view.isBlock = line.isBlock
                Self.place(view, in: list, decorations)
                views[line.group] = view
                Motion.withoutAnimation {
                    view.frame = animated ? starts[line.group] ?? Self.top(of: line.frame) : line.frame
                    // Fades in with its header, so it never shows over the
                    // members' fills before they indent.
                    view.alphaValue = animated ? 0 : 1
                }
                return view
            }()
            if view.isBlock != line.isBlock {
                view.isBlock = line.isBlock
                Self.place(view, in: list, decorations)
            }
            view.rail = line.localRail
            view.color = line.color
            view.background = line.background
            view.strength = SidebarGroupLine.opacity(level: line.level)
            moves.append((view, line.frame))
        }
        var leaving: [(GroupLineView, CGRect)] = []
        for (group, view) in gone {
            views[group] = nil
            leaving.append((view, Self.top(of: view.frame)))
        }
        leavingViews.removeAll { $0.superview == nil }
        leavingViews += leaving.map(\.0)
        if animated {
            // The frames go to the caller's render-server springs (`springs`), every line's, an unmoved one's too
            // (with movement off that one's earlier spring comes off). The fades: a row move runs them with its rows'
            // (`fades`), a drag in the AppKit block (`changes`).
            let fades = moves.filter { $0.0.alphaValue != 1 }.map { ($0.0 as NSView, CGFloat(1)) } + leaving.map { ($0.0 as NSView, CGFloat(0)) }
            let changes = { for (view, alpha) in fades { view.animator().alphaValue = alpha } }
            return (changes, leaving.map(\.0), (moves + leaving).map { ($0.0 as NSView, $0.1) }, fades)
        }
        // Without motion the lines take their frames in one step: a spring (or an open's clip) an earlier move left on one comes off.
        SidebarDragSpring.stop(moves.map(\.0) + leaving.map(\.0))
        moves.forEach { $0.0.clearFoldClip() }
        let changes = {
            for (view, frame) in moves {
                view.animator().frame = frame
                view.animator().alphaValue = 1
            }
            for (view, frame) in leaving {
                view.animator().frame = frame
                view.animator().alphaValue = 0
            }
        }
        return (changes, leaving.map(\.0), [], [])
    }

    /// Group `group`'s shown line (a fold clips it with its members, `clipFold`).
    func view(for group: GroupID) -> NSView? { views[group] }

    /// Shows at once, at its frame, the line of each group in `lines` that has
    /// none (a group whose rows a drag hid: the last apply left its line out),
    /// and leaves every other line, moving or not, as it is. The shown line joins `lines`: a fold keeps the lines
    /// it does not touch from there, and without it the next fold took this line away.
    func showMissing(_ lines: [SidebarGroupLine], in list: NSView, above decorations: NSView) {
        for line in lines where views[line.group] == nil {
            self.lines.removeAll { $0.group == line.group }
            self.lines.insert(line, at: self.lines.firstIndex { $0.frame.minY > line.frame.minY } ?? self.lines.count) // list order
            let view = GroupLineView()
            view.isBlock = line.isBlock
            Self.place(view, in: list, decorations)
            views[line.group] = view
            Motion.withoutAnimation {
                view.frame = line.frame
                view.alphaValue = 1
            }
            view.rail = line.localRail
            view.color = line.color
            view.background = line.background
            view.strength = SidebarGroupLine.opacity(level: line.level)
        }
    }

    /// Moves every line by `dy` at once, with the rows and the scroll offset.
    func shift(by dy: CGFloat) {
        for view in views.values { view.frame.origin.y += dy }
        // A line still fading out would stay at the old offset: it goes now.
        leavingViews.forEach { $0.removeFromSuperview() }
        leavingViews.removeAll()
    }

    /// Takes the rows' springs (`SidebarDragSpring.move(_:in:)`) off every line, the leaving ones too: the
    /// display went to sleep mid-move, so each line shows its frame now.
    func stopSprings() {
        SidebarDragSpring.stop(Array(views.values) + leavingViews.compactMap { $0 as? GroupLineView })
    }

    /// Puts each shown line exactly on its frame (`RowMotion.land`: the spring stops near it, not on it).
    func land() {
        for line in lines { views[line.group]?.frame = line.frame }
        views.values.forEach { $0.clearFoldClip() } // an open's clip (`clipFold`) ends with the last move
    }

    /// Resizes shown group blocks and rails directly after a list width change, with no animation proxies.
    func resize(to new: [SidebarGroupLine], in list: NSView, above decorations: NSView) {
        lines = new
        var gone = views
        for line in new {
            gone[line.group] = nil
            let view = views[line.group] ?? {
                let view = GroupLineView()
                view.isBlock = line.isBlock
                Self.place(view, in: list, decorations)
                views[line.group] = view
                view.alphaValue = 1
                return view
            }()
            if view.isBlock != line.isBlock {
                view.isBlock = line.isBlock
                Self.place(view, in: list, decorations)
            }
            if view.layer?.animationKeys()?.isEmpty == false { SidebarDragSpring.stop([view]) }
            view.clearFoldClip()
            view.rail = line.localRail
            view.color = line.color
            view.background = line.background
            view.strength = SidebarGroupLine.opacity(level: line.level)
            if view.frame != line.frame { view.frame = line.frame }
            if view.alphaValue != 1 { view.alphaValue = 1 }
        }
        for (group, view) in gone {
            views[group] = nil
            if view.layer?.animationKeys()?.isEmpty == false { SidebarDragSpring.stop([view]) }
            view.removeFromSuperview()
        }
        for view in leavingViews {
            if view.layer?.animationKeys()?.isEmpty == false { SidebarDragSpring.stop([view]) }
            view.removeFromSuperview()
        }
        leavingViews.removeAll()
    }

    /// A rail sits among the rows, left of their fills. A block goes under every row, below `decorations` (the list's
    /// lowest view), so the rows' own hover, selection and drop fills draw over it.
    private static func place(_ view: GroupLineView, in list: NSView, _ decorations: NSView) {
        list.addSubview(view, positioned: view.isBlock ? .below : .above, relativeTo: decorations)
    }

    /// A line's zero-height start: its top edge, under the header bar.
    private static func top(of frame: CGRect) -> CGRect {
        CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: 0)
    }
}
