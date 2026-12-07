import AppKit
import CmuxNextDesign

/// A pinned workspace's color, drawn as its list row draws it: the same look (``WorkspaceColorLook``, set on the item by
/// `SidebarItemInfo.showingColor`) with the same painter (``WorkspaceColorPainter``), the glass over the item's fill (a
/// tile's well), the `fill` style in the fill's place and the `leftRail` style's bar at its leading edge. Before, #75022
/// gave the list row the glass and left a pinned workspace on the old dot, or no color with no icon (Lawrence 2026-12-06:
/// "workspaces/tab color needs to apply to pinned workspaces/screens/tabs properly").
extension SidebarItemRowView {
    /// The item's state as its color steps with it: shown, in the multi-selection, hovered.
    var colorState: WorkspaceColorLook.State {
        WorkspaceColorLook.State(selected: info.isActive, softSelected: info.isSecondarySelected,
                                 hovered: (isHovered || isPressed) && DesignSettings.shared.showsHoverFills)
    }

    /// The layer the color lies over: a tile's well, else the item's fill.
    private var colorGround: CALayer { style == .favorite ? chip : pill }

    /// Inside `updateLayer`'s theme scope: washes the glass over the item's fill and inks the rail; returns the fill a
    /// `fill` look (or a washed rail) paints in place of the gray steps, nil to keep them.
    func paintColor() -> NSColor? {
        guard let host = layer else { return nil }
        let painted = colorPainter.paint(info.colorLook, colorState, in: host, above: colorGround)
        if let look = info.colorLook, look.style == .leftRail, WorkspaceRailLook.standard.drawsBar {
            colorRail.backgroundColor = WorkspaceColorPainter.railInk(look, colorState).cgColor
            if colorRail.superlayer == nil {
                colorRail.actions = ["backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
            }
            WorkspaceColorPainter.keep(colorRail, in: host, above: colorPainter.glass ?? colorGround)
            colorRail.isHidden = false
        } else {
            colorRail.isHidden = true
        }
        layoutColor()
        return painted
    }

    /// Fits the glass to the item's fill (or well) and lays the rail on its leading edge, on the title's line.
    func layoutColor() {
        let ground = colorGround
        colorPainter.fit(ground.frame, cornerRadius: ground.cornerRadius, maskedCorners: ground.maskedCorners, curve: ground.cornerCurve)
        guard !colorRail.isHidden else { return }
        let rail = WorkspaceRailLook.standard
        let height = min(ground.frame.height, (SidebarStyle.titleFont.capHeight + Metrics.space1).rounded())
        // On the title's line in a row; a tile's caption sits under its well, so a tile's bar centers on the well.
        let centerY = style == .favorite || title.isHidden || title.frame.isEmpty ? ground.frame.midY : title.frame.midY
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        colorRail.frame = CGRect(x: ground.frame.minX + rail.lead, y: (centerY - height / 2).rounded(), width: rail.barWidth, height: height)
        colorRail.cornerRadius = rail.rounded ? rail.barWidth / 2 : 0
        CATransaction.commit()
    }
}
