import AppKit
import CmuxNextDesign

/// Draws a colored workspace's ``WorkspaceColorLook`` on a row: the glass wash (`GroupColor.paintGlass`), the `fill`
/// style's fill and the `leftRail` style's bar ink, for the row's state. The one painter of the list's row
/// (`WorkspaceRowView`) and a pinned workspace's item (`SidebarItemRowView`), so a workspace's color draws the same
/// pinned or not (Lawrence 2026-12-06: "workspaces/tab color needs to apply to pinned workspaces/screens/tabs properly").
@MainActor final class WorkspaceColorPainter {
    /// The glass wash, made on first need (nil for every other look).
    private(set) var glass: CAGradientLayer?

    /// Paints `look` in `state` inside the host's theme scope: a `glass` look washes its layer over the host's fill (made
    /// as `host`'s sublayer above `fill`, or at the bottom, on first need) and returns nil, so the gray steps under it
    /// still say hover and selection; a `fill` look, or a washed `leftRail` one, returns the fill to paint in their place.
    /// `hidden` keeps the wash off (a row that runs into the content card).
    func paint(_ look: WorkspaceColorLook?, _ state: WorkspaceColorLook.State, in host: CALayer, above fill: CALayer? = nil,
               rail: WorkspaceRailLook = .standard, hidden: Bool = false) -> NSColor? {
        guard let look else {
            remove()
            return nil
        }
        guard look.style == .glass else {
            remove()
            let alpha = look.fillAlpha(state, rail: rail)
            return alpha > 0 ? look.color.swatch.withAlphaComponent(alpha) : nil
        }
        let wash = glass ?? make(in: host, above: fill)
        if fill != nil { Self.keep(wash, in: host, above: fill) } // a row's wash stays where it was made, at the bottom
        wash.isHidden = hidden
        GroupColor.paintGlass(wash, color: look.color.glassColor, alpha: look.glassAlpha(state), top: wash.contentsAreFlipped() ? 0 : 1)
        return nil
    }

    /// The `leftRail` bar's ink in `state` (``WorkspaceRailLook/ink``), dimmed with the row.
    static func railInk(_ look: WorkspaceColorLook, _ state: WorkspaceColorLook.State, rail: WorkspaceRailLook = .standard) -> NSColor {
        let ink = rail.ink == .swatch ? look.color.swatch : look.color.railColor(emphasized: state.selected, muted: rail.ink == .muted)
        return ink.withAlphaComponent(state.dim)
    }

    /// Fits the wash to the row's fill: `frame`, with the fill's corners.
    func fit(_ frame: CGRect, cornerRadius: CGFloat, maskedCorners: CACornerMask, curve: CALayerCornerCurve) {
        guard let glass else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        (glass.frame, glass.cornerRadius, glass.maskedCorners, glass.cornerCurve) = (frame, cornerRadius, maskedCorners, curve)
        CATransaction.commit()
    }

    /// Drops the wash (an uncolored row, or another look).
    func remove() {
        glass?.removeFromSuperlayer()
        glass = nil
    }

    /// What the badge's cutout ring sits on over a glass row's middle: `ground` with the wash over it, so the ring blends
    /// into the tint instead of drawing a gray halo. The wash's stops run 1.35x at the top to 0.75x at the bottom: about
    /// 1.05x across the middle, where the badge is.
    static func backdrop(_ ground: NSColor, _ look: WorkspaceColorLook, _ state: WorkspaceColorLook.State) -> NSColor {
        let fraction = min(1, look.glassAlpha(state) * 1.05)
        let tint = look.color.glassColor.usingColorSpace(.sRGB) ?? look.color.glassColor
        return ground.usingColorSpace(.sRGB)?.blended(withFraction: fraction, of: tint) ?? ground
    }

    /// Keeps `layer` right over `fill` in `host` (at the bottom without one): a view that changes which layer is its fill
    /// (a pinned item turned from a row into a tile, whose fill is then its well) moves its wash and bar with it.
    static func keep(_ layer: CALayer, in host: CALayer, above fill: CALayer?) {
        let layers = host.sublayers ?? []
        guard let fill, fill.superlayer === host, let at = layers.firstIndex(where: { $0 === fill }) else {
            if layer.superlayer !== host || layers.first !== layer { host.insertSublayer(layer, at: 0) }
            return
        }
        guard layer.superlayer !== host || layers.firstIndex(where: { $0 === layer }) != at + 1 else { return }
        host.insertSublayer(layer, above: fill)
    }

    private func make(in host: CALayer, above fill: CALayer?) -> CAGradientLayer {
        let wash = CAGradientLayer()
        wash.actions = ["colors": NSNull(), "locations": NSNull(), "borderColor": NSNull(), "borderWidth": NSNull(), "bounds": NSNull(),
                        "position": NSNull(), "startPoint": NSNull(), "endPoint": NSNull(), "cornerRadius": NSNull(),
                        "maskedCorners": NSNull(), "hidden": NSNull()]
        wash.cornerCurve = Metrics.tabCornerCurve
        wash.masksToBounds = true
        // Over the row's own fill, under its content.
        if fill != nil { Self.keep(wash, in: host, above: fill) } else { host.insertSublayer(wash, at: 0) }
        glass = wash
        return wash
    }
}
