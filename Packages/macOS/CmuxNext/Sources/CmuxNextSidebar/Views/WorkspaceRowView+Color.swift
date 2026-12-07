import AppKit
import CmuxNextDesign

/// `workspaceColors.indicatorStyle` (#25653): a colored workspace's row tinted with a glass wash of its color
/// (`glass`, the default: Lawrence 2026-12-05, #75022), as a short bar at its leading edge (`leftRail`) or filled
/// with its color (`fill`), in place of the dot before its name. The glass wash lies over the row's own gray
/// steps, so hover and selection read as on every row, and steps up with them. The
/// fill steps up for hover, multi-selection and selection, so a selected colored row still reads
/// as selected; light and dark both use the group color's own swatch. The bar is a quiet mark on the
/// title's line (`GroupColor.railRGB(_:emphasized:)`), a step stronger on a selected row (Lawrence
/// 2026-11-20, "these colors look horrible by default": the full-strength swatch ran the row's whole
/// height). An archived row dims both.
extension WorkspaceRowView {
    /// A `glass` row's wash (``WorkspaceColorPainter``), nil for every other row.
    var glassLayer: CAGradientLayer? { colorPainter.glass }

    func configureColor(_ content: WorkspaceRowContent) {
        let next = content.rowColor.map { WorkspaceColorLook($0, style: content.colorStyle) }
        guard next != rowColor || content.railLook != railLook else { return }
        (rowColor, railLook) = (next, content.railLook)
        let bar = next?.style == .leftRail && railLook.drawsBar
        if bar, colorRail.superview == nil {
            colorRail.wantsLayer = true
            addSubview(colorRail, positioned: .below, relativeTo: nil)
        }
        colorRail.layer?.cornerRadius = railLook.rounded ? railLook.barWidth / 2 : 0
        colorRail.isHidden = !bar
        if next?.style != .glass { colorPainter.remove() }
        (needsDisplay, needsLayout) = (true, true)
    }

    /// The row's state as its color steps with it (``WorkspaceColorLook/State``), dimmed when archived.
    var colorState: WorkspaceColorLook.State {
        WorkspaceColorLook.State(selected: isDropTarget || isSelected, softSelected: isSecondarySelected || isOnScreen,
                                 hovered: isHovered && !isPlaceholderRow && DesignSettings.shared.showsHoverFills,
                                 dim: isArchived ? SidebarStyle.archivedAlpha : 1)
    }

    /// Inside `updateLayer`'s theme scope, after the title's ink is set: paints a `glass` row's wash, tints a `leftRail`
    /// row's bar and title (``WorkspaceRailLook``) and returns the fill a `fill`-style row, or a washed `leftRail` row,
    /// paints for its state; nil for any other row (it keeps the gray steps). The pinned item draws the same look with
    /// the same painter (`SidebarItemRowView+Color`).
    func colorFill() -> NSColor? {
        guard let rowColor, let host = layer else { return nil }
        let state = colorState
        // A row that runs into the content card (flush-goo) reads as part of the card: no wash, no hairline across the
        // join, as its fill gives way to the card's.
        let painted = colorPainter.paint(rowColor, state, in: host, rail: railLook, hidden: runsIntoCard)
        if rowColor.style == .glass { layoutGlass() }
        if rowColor.style == .leftRail {
            colorRail.layer?.backgroundColor = WorkspaceColorPainter.railInk(rowColor, state, rail: railLook).cgColor
            if railLook.titleTint > 0, let tinted = title.textColor.blended(withFraction: railLook.titleTint, of: rowColor.color.swatch) {
                title.textColor = tinted
            }
        }
        return painted
    }

    /// Lays the bar out (``WorkspaceRailLook``): down the row inside its inset, or a short pill on the title's line
    /// centered on `centerY` (the name line's center), `lead` from the fill's leading edge.
    func layoutColorRail(in bounds: NSRect, centerY: CGFloat) {
        layoutGlass()
        guard !colorRail.isHidden else { return }
        // A started workspace's rail moves in with its content (`treeDepth`), clear of its parent's. The bar sits in the
        // row's leading inset, left of the one title edge, so a colored title starts where every other does (Lawrence
        // 2026-11-09, "red dot on left feels weird").
        let inset = Metrics.space1, indent = CGFloat(treeDepth) * SidebarStyle.treeIndent, look = railLook
        let full = max(0, bounds.height - 2 * inset)
        let height = look.length == .row ? full : min(full, (SidebarStyle.titleFont.capHeight + Metrics.space1).rounded())
        let y = look.length == .row ? bounds.minY + inset : (centerY - height / 2).rounded()
        colorRail.frame = NSRect(x: bounds.minX + indent + look.lead, y: y, width: look.barWidth, height: height)
    }

    /// What the badge's cutout ring sits on (`updateLayer`, theme-scoped): the row's fill, and on a glass row the wash
    /// over it at the row's middle, so the ring blends into the tint instead of drawing a gray halo.
    func badgeBackdropColor(_ painted: NSColor?) -> CGColor {
        let base = Self.badgeBackdrop(painted)
        guard let rowColor, rowColor.style == .glass, !runsIntoCard, let ground = NSColor(cgColor: base) else { return base }
        return WorkspaceColorPainter.backdrop(ground, rowColor, colorState).cgColor
    }

    /// Fits the wash to the row's fill (the row's own layer).
    private func layoutGlass() {
        guard let host = layer else { return }
        colorPainter.fit(host.bounds, cornerRadius: host.cornerRadius, maskedCorners: host.maskedCorners, curve: Metrics.tabCornerCurve)
    }
}
