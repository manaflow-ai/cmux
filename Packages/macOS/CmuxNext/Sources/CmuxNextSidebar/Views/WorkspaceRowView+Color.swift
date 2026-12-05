import AppKit
import CmuxNextDesign

/// `workspaceColors.indicatorStyle` (#25653): a colored workspace's row as a short bar at its leading
/// edge (`leftRail`) or filled with its color (`fill`), in place of the dot before its name. The
/// fill steps up for hover, multi-selection and selection, so a selected colored row still reads
/// as selected; light and dark both use the group color's own swatch. The bar is a quiet mark on the
/// title's line (`GroupColor.railRGB(_:emphasized:)`), a step stronger on a selected row (Lawrence
/// 2026-11-20, "these colors look horrible by default": the full-strength swatch ran the row's whole
/// height). An archived row dims both.
///
/// A Debug color style (`appearance.colorStyle`, ``WorkspaceRailLook/init(style:)``) draws its own mark here too: a
/// palette, a flat, fading or glass wash, a colored title or a Finder tag after the name.
extension WorkspaceRowView {
    /// The fill's opacity of the color swatch at rest, hovered, softly selected and selected.
    static let colorFillAlpha: (rest: CGFloat, hover: CGFloat, soft: CGFloat, selected: CGFloat) = (0.26, 0.34, 0.40, 0.52)
    /// The Finder tag's diameter and its gap after the title's last glyph.
    static let colorTagSize: (side: CGFloat, gap: CGFloat) = (8, 5)

    func configureColor(_ content: WorkspaceRowContent) {
        let next = content.rowColor.map { (color: $0, style: content.colorStyle) }
        guard next?.color != rowColor?.color || next?.style != rowColor?.style || content.railLook != railLook else { return }
        (rowColor, railLook) = (next, content.railLook)
        let bar = next?.style == .leftRail && railLook.drawsBar
        if bar, colorRail.superview == nil {
            colorRail.wantsLayer = true
            addSubview(colorRail, positioned: .below, relativeTo: nil)
        }
        colorRail.layer?.cornerRadius = railLook.rounded ? railLook.barWidth / 2 : 0
        colorRail.isHidden = !bar
        let leftRail = next?.style == .leftRail
        if !(leftRail && railLook.wash > 0 && railLook.washShape != .flat) { removeColorWash() }
        if !(leftRail && railLook.tag) { removeColorTag() }
        (needsDisplay, needsLayout) = (true, true)
    }

    /// Inside `updateLayer`'s theme scope, after the title's ink is set: tints a `leftRail` row's bar and title
    /// (``WorkspaceRailLook``), paints its fading or glass wash and its tag, and returns the fill a `fill`-style row, or
    /// a flat-washed `leftRail` row, paints for its state; nil for any other row (it keeps the gray steps).
    func colorFill() -> NSColor? {
        guard let rowColor else { return nil }
        let dim = isArchived ? SidebarStyle.archivedAlpha : 1
        let emphasized = isDropTarget || isSelected
        let hovered = isHovered && !isPlaceholderRow && DesignSettings.shared.showsHoverFills
        guard rowColor.style == .fill else {
            let look = railLook, color = rowColor.color
            let swatch = color.styleColor(look.palette)
            let ink = look.ink == .swatch ? swatch
                : color.railColor(emphasized: emphasized, muted: look.ink == .muted, palette: look.palette)
            colorRail.layer?.backgroundColor = ink.withAlphaComponent(dim).cgColor
            if look.titleInk {
                title.textColor = titleInk(color, palette: look.palette).withAlphaComponent(dim)
            } else if look.titleTint > 0, let tinted = title.textColor.blended(withFraction: look.titleTint, of: swatch) {
                title.textColor = tinted
            }
            if look.tag { paintColorTag(swatch.withAlphaComponent(dim)) }
            guard look.wash > 0 else { return nil }
            // A washed row keeps its states: the wash steps up on hover and doubles when selected.
            let alpha = (emphasized ? look.wash * 2 : isSecondarySelected || isOnScreen ? look.wash * 1.5
                : hovered ? look.wash * 1.3 : look.wash) * dim
            guard look.washShape == .flat else {
                paintColorWash(swatch, alpha: alpha, shape: look.washShape)
                return nil // the gray steps stay under the wash, so selection reads as it does on every row
            }
            return swatch.withAlphaComponent(alpha)
        }
        let a = Self.colorFillAlpha
        let alpha = emphasized ? a.selected : isSecondarySelected || isOnScreen ? a.soft : hovered ? a.hover : a.rest
        return rowColor.color.swatch.withAlphaComponent(alpha * dim)
    }

    /// The title's ink in `color`: the palette's color with only its lightness moved until it reads at 4.5:1 on the
    /// sidebar and on every state fill over it (hover, multi-selection or on screen, selection), so it never changes
    /// as the row's state does.
    private func titleInk(_ color: GroupColor, palette: ColorStylePalette) -> NSColor {
        let tokens = ThemeContext.active ?? ThemeScope.app.tokens
        return color.textRGB(palette, tokens: tokens, on: GroupColor.titleSurfaces(tokens, over: GroupColor.ground(tokens))).nsColor
    }

    /// Lays the bar out (``WorkspaceRailLook``): down the row inside its inset, or a short pill on the title's line
    /// centered on `centerY` (the name line's center), `lead` from the fill's leading edge.
    func layoutColorRail(in bounds: NSRect, centerY: CGFloat) {
        layoutColorWash()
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

    // MARK: Wash (fade, glass)

    /// Paints the fading or glass wash in `color` at `alpha` (theme-scoped, from `updateLayer`).
    private func paintColorWash(_ color: NSColor, alpha: CGFloat, shape: WorkspaceRailLook.WashShape) {
        guard let host = layer else { return }
        let wash = colorWashLayer ?? makeColorWash(in: host)
        let c = color.usingColorSpace(.sRGB) ?? color
        func tint(_ a: CGFloat) -> CGColor { c.withAlphaComponent(min(1, a)).cgColor }
        switch shape {
        case .fade:
            // The color at the leading edge, eased out by about half the row (an eased ramp: no band where it ends).
            (wash.startPoint, wash.endPoint) = (CGPoint(x: 0, y: 0.5), CGPoint(x: 1, y: 0.5))
            wash.colors = [tint(alpha), tint(alpha * 0.62), tint(alpha * 0.26), tint(alpha * 0.06), tint(0)]
            wash.locations = [0, 0.14, 0.32, 0.48, 0.62]
            wash.borderWidth = 0
        case .glass:
            // Stronger at the top, with a lit top edge, as light catches a pane of tinted glass.
            let top: CGFloat = wash.contentsAreFlipped() ? 0 : 1
            (wash.startPoint, wash.endPoint) = (CGPoint(x: 0.5, y: top), CGPoint(x: 0.5, y: 1 - top))
            let lit = c.blended(withFraction: 0.45, of: .white) ?? c
            wash.colors = [lit.withAlphaComponent(min(1, alpha * 1.9)).cgColor, tint(alpha * 1.35), tint(alpha * 0.75)]
            wash.locations = [0, 0.08, 1]
            wash.borderWidth = Metrics.dividerThickness
            wash.borderColor = tint(alpha * 1.6)
        case .flat:
            break
        }
    }

    private func makeColorWash(in host: CALayer) -> CAGradientLayer {
        let wash = CAGradientLayer()
        wash.actions = ["colors": NSNull(), "locations": NSNull(), "borderColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
        wash.cornerCurve = Metrics.tabCornerCurve
        wash.masksToBounds = true
        host.insertSublayer(wash, at: 0) // over the row's own fill, under its content
        colorWashLayer = wash
        layoutColorWash()
        return wash
    }

    /// Fits the wash to the row's fill.
    private func layoutColorWash() {
        guard let wash = colorWashLayer, let host = layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        (wash.frame, wash.cornerRadius, wash.maskedCorners) = (host.bounds, host.cornerRadius, host.maskedCorners)
        CATransaction.commit()
    }

    func removeColorWash() {
        colorWashLayer?.removeFromSuperlayer()
        colorWashLayer = nil
    }

    // MARK: Tag (Finder)

    /// Paints the tag circle (theme-scoped): the color with a hairline ring a shade darker, as Finder draws a tag.
    private func paintColorTag(_ color: NSColor) {
        let tag = colorTagLayer ?? makeColorTag()
        tag.backgroundColor = color.cgColor
        tag.borderColor = (color.blended(withFraction: 0.28, of: .black) ?? color).cgColor
    }

    private func makeColorTag() -> CALayer {
        let tag = CALayer()
        tag.actions = ["backgroundColor": NSNull(), "borderColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
        tag.borderWidth = Metrics.dividerThickness
        tag.cornerRadius = Self.colorTagSize.side / 2
        wantsLayer = true
        layer?.addSublayer(tag)
        colorTagLayer = tag
        needsLayout = true
        return tag
    }

    /// Places the tag after the title's last glyph (at the title's end when it is clipped), on its line; it gives way,
    /// as the other trailing marks do, when the hover controls starting at `coverStart` would meet it.
    func layoutColorTag(coverStart: CGFloat?) {
        guard let tag = colorTagLayer else { return }
        let (side, gap) = Self.colorTagSize
        let visibleEnd = title.frame.maxX - title.trailingOcclusion
        let textEnd = min(title.frame.minX + title.intrinsicContentSize.width, visibleEnd - side - gap)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tag.frame = NSRect(x: (textEnd + gap).rounded(), y: (title.frame.midY - side / 2).rounded(), width: side, height: side)
        tag.isHidden = title.isHidden || coverStart.map { tag.frame.maxX > $0 - Metrics.space1 } == true
        CATransaction.commit()
    }

    func removeColorTag() {
        colorTagLayer?.removeFromSuperlayer()
        colorTagLayer = nil
    }
}
