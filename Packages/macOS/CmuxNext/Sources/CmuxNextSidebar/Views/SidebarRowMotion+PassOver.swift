import AppKit
import CmuxNextDesign

/// The pass-over rule of a row move (`RowMotion.run`): which rows pass over others, how a passing row covers the
/// rows under it on an opaque ground (`cover`, `refill`), and the ground itself (`rowGround`).
extension RowMotion {
    /// A row this move takes across other rows passes over them (`SidebarRowCrossings`: of two rows that trade places,
    /// the one that travels farther; a workspace whose chat's turn changed going to the top of its list, a re-sort,
    /// the selected row moved): it draws above them, the farthest traveller on top, and it covers them itself: its
    /// background shows its fill over the sidebar's opaque ground until the move has settled, then fades to its own
    /// fill (`passOverCover`, on the render server, gone once it ends), so no title shows through another while every
    /// crossed row stays drawn at full opacity (cx-bqm6, cx-ai79; Leo 2026-11-08: "there's like still a bit of a
    /// flicker on that, like individual top group"). In a see-through window no opaque color matches what is behind
    /// the rows: there nothing is covered and nothing hides. The rows that pass over others are returned, this
    /// move's and the ones still on their way from the move before, and each row under one is clipped to the part
    /// the passing row is not over once the move's springs are on (`SidebarRowPassClip`). Empty on an opaque ground.
    func passOver(in list: SidebarListView, from old: SidebarLayout, to layout: SidebarLayout) -> [SidebarRowView] {
        // A cover belongs to one move: a later update takes it off every row first. A row gets one again when it
        // passes over others in this move, or when its cover still ran: it is still on its way from the move
        // before (a second change a few frames after the first), and would show the rows under it for the rest.
        var flying: [SidebarRowView] = []
        for view in list.rowViews.values where view.layer?.animation(forKey: Self.coverKey) != nil {
            view.layer?.removeAnimation(forKey: Self.coverKey)
            flying.append(view)
        }
        // A dragged row is hidden under its lifted card, which already draws
        // above the list: no row passes under it, so none hides (cx-ikxz).
        // A row still opening (listed, then placed: New Workspace in New Group) draws nothing yet
        // to pass over with: the rows it crosses stay as they are.
        let rows = targets.compactMap { view, _ -> (view: SidebarRowView, slot: SidebarRowCrossings.Slot)? in
            guard !list.suppressed.contains(view.key), let was = old.row(for: view.key)?.y,
                  let now = layout.row(for: view.key)?.y else { return nil }
            return (view, SidebarRowCrossings.Slot(was: was, now: now))
        }
        let movers = SidebarRowCrossings(rows.map(\.slot)).movers.map { rows[$0] }
        flying.removeAll { view in list.suppressed.contains(view.key) || movers.contains { $0.view === view } }
        // The rows a see-through move before raised that are still on their way: they stay above the rows under them.
        let now = CACurrentMediaTime()
        let passing = list.rowViews.values.filter { view in
            (view.passesOverUntil ?? 0) > now && !list.suppressed.contains(view.key) && !movers.contains { $0.view === view }
        }
        guard !movers.isEmpty || !flying.isEmpty || !passing.isEmpty else { return [] }
        // Only a row that crosses rows is raised: re-adding a view delays its
        // first frames, so a row an insert pushes down would lag the new row
        // opening above it (cx-ai79). The nearest traveller first: the farthest ends on top.
        var top = list.subviews.last(where: { $0 is SidebarRowView })
        for (view, _) in movers where view !== top {
            list.addSubview(view, positioned: .above, relativeTo: top)
            top = view
        }
        if let ground = Self.rowGround(of: list) {
            // A group's block or card lies under its rows (`SidebarGroupLineViews.place`): a row in one moves on
            // the block's paint over the sidebar's.
            let blocks = list.subviews.compactMap { $0 as? GroupLineView }.filter { $0.isBlock && !$0.isHidden }
            for view in movers.map(\.view) + flying {
                // The fill the row shows once it lands (a selection this change made paints now), under the cover.
                view.displayIfNeeded()
                let middle = NSPoint(x: view.frame.midX, y: view.frame.midY)
                let paints = blocks.filter { $0.frame.contains(middle) }.compactMap { $0.layer?.backgroundColor }
                Self.cover(view, over: paints.compactMap(Self.rgb).reduce(ground) { below, paint in paint.composited(over: below) })
            }
            return []
        }
        return passing + movers.map(\.view)
    }

    /// Holds `view`'s background at its fill over `ground`, what the sidebar shows behind it, for one move
    /// (`passOverCover`); `began`: the cover goes on from an earlier one's start.
    private static func cover(_ view: SidebarRowView, over ground: ThemeRGB, began: CFTimeInterval? = nil) {
        guard let layer = view.layer else { return }
        let fill = layer.backgroundColor
        let cover = fill.flatMap(rgb).map { $0.composited(over: ground) } ?? ground
        guard let hold = Motion.sidebar.passOverCover(.move, cover: cover.cgColor, fill: fill, in: view.window) else { return }
        hold.beginTime = began ?? layer.convertTime(CACurrentMediaTime(), from: nil)
        view.passOverGround = ground
        layer.add(hold, forKey: coverKey)
    }

    /// `view`'s fill changed while its cover runs (the row was selected or hovered on its way): the cover goes on
    /// from where it is over the new fill, so the new fill shows at once and the rows under the row stay hidden.
    static func refill(_ view: SidebarRowView) {
        guard let ground = view.passOverGround, let running = view.layer?.animation(forKey: coverKey) else { return }
        cover(view, over: ground, began: running.beginTime)
    }

    private static let coverKey = "cmux.passOverCover"

    private static func rgb(_ color: CGColor) -> ThemeRGB? {
        guard let rgb = NSColor(cgColor: color)?.usingColorSpace(.sRGB) else { return nil }
        return ThemeRGB(red: rgb.redComponent, green: rgb.greenComponent, blue: rgb.blueComponent, alpha: rgb.alphaComponent)
    }

    /// The opaque color the sidebar shows behind its rows: the theme's sidebar background under what the sidebar's
    /// own views paint over it (`appearance.surfaces.sidebar`, the rail's overlay). Nil in a see-through window
    /// (translucent, frosted, glass, a picture), where the desktop or the picture shows through and no opaque color
    /// matches it, and in a floating sidebar, whose card is overlay glass.
    private static func rowGround(of list: SidebarListView) -> ThemeRGB? {
        list.performWithTheme {
            let scope = list.themeScope, tokens = scope.tokens
            let backdrop = WindowBackdrop(tokens, reduceTransparency: ReduceTransparency.shared.isEnabled,
                                          selection: scope.backdropSelection, tintOpacity: scope.backdropTintOpacity)
            guard backdrop.isOpaque else { return nil }
            var fills: [CGColor] = []
            var ancestor = list.superview
            while let view = ancestor {
                if let fill = view.layer?.backgroundColor, fill.alpha > 0 { fills.append(fill) }
                // A floating card sits on overlay glass (`floatGlass`, a sibling, not an ancestor): its color is not
                // one this walk reads, so the crossed rows hide instead, as in a see-through window.
                if let container = view as? SidebarContainerView {
                    if !container.floatGlass.isHidden { return nil }
                    break
                }
                if view === list.window?.contentView { break }
                ancestor = view.superview
            }
            return fills.reversed().reduce(tokens.sidebarBackground.withAlpha(1)) { ground, fill in
                rgb(fill).map { $0.composited(over: ground) } ?? ground
            }
        }
    }
}
