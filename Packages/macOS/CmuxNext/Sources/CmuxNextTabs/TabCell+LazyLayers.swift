import AppKit
import CmuxNextDesign
import CmuxNextIcons
import QuartzCore

// Layers a tab needs only sometimes, created on first need and removed when
// unused (architecture.md 3: 100 idle tabs cost five layers each).
extension TabCell {
    // MARK: - Lazy layers (z-order: icon, spinner, badge, title, close)

    /// The shared status indicator in the icon slot, created while the tab
    /// is busy (`StatusIndicatorLayer`, the same one sidebar rows draw).
    func makeSpinner() -> StatusIndicatorLayer {
        if let spinnerLayer { return spinnerLayer }
        let spinner = StatusIndicatorLayer()
        spinner.hostIsFlipped = true // the strip's tab layers live in a FlippedView
        spinner.contentsScale = scale
        themeScope.perform { spinner.colors = .current(loading: StatusIndicatorAppearance.shared.config.settings.color) }
        layer.insertSublayer(spinner.layer, above: iconLayer)
        spinnerLayer = spinner
        return spinner
    }

    func makeBadge() -> CALayer {
        if let badgeLayer { return badgeLayer }
        let badge = CALayer()
        badge.actions = Self.noActions
        layer.insertSublayer(badge, below: titleLayer)
        badgeLayer = badge
        applyBadgeColor()
        return badge
    }

    func applyBadgeColor() {
        guard let badgeLayer else { return }
        themeScope.perform {
            let nextColor = badgeColor?.cgColor
            if badgeLayer.backgroundColor != nextColor { badgeLayer.backgroundColor = nextColor }
        }
    }

    func makeCloseLayers() -> (background: CALayer, glyph: CALayer) {
        if let closeBackgroundLayer, let closeGlyphLayer { return (closeBackgroundLayer, closeGlyphLayer) }
        let background = CALayer()
        background.cornerCurve = .continuous
        background.actions = Self.noActions
        let glyph = CALayer()
        glyph.actions = Self.noActions
        glyph.contentsGravity = .resizeAspect
        glyph.contentsScale = scale
        layer.insertSublayer(background, above: titleLayer)
        layer.insertSublayer(glyph, above: background)
        closeBackgroundLayer = background
        closeGlyphLayer = glyph
        applyCloseColors(animated: false)
        return (background, glyph)
    }

    func applyCloseColors(animated: Bool = false) {
        guard let closeBackgroundLayer, let closeGlyphLayer else { return }
        if metrics.closeColors.isSet { return TabCloseThemeColors(cell: self).apply(animated: animated) } // the theme's close colors (`appearance.tabClose.*`)
        themeScope.perform {
            // Match the sidebar workspace row's close button (`SidebarIconButton.rowClose` + `ChromeHover`):
            // icon-pack `.actionClose` tinted secondary at rest and primary on hover/press, over the shared
            // `ChromeHover` fill (`Palette.hoverFill` / `Palette.pressedFill`).
            let tint = isCloseHovered || isClosePressed ? Palette.textPrimary : Palette.textSecondary
            closeGlyphTint = tint
            if closeGlyphLayer.animation(forKey: ColorTransition.layerKey) != nil {
                closeGlyphLayer.removeAnimation(forKey: ColorTransition.layerKey)
            }
            if closeGlyphLayer.mask != nil { closeGlyphLayer.mask = nil }
            if closeGlyphLayer.backgroundColor != nil { closeGlyphLayer.backgroundColor = nil }
            if closeGlyphLayer.contentsScale != scale { closeGlyphLayer.contentsScale = scale }
            let nextImage = TabPackIconCache.shared.image(name: .actionClose, tint: tint, size: metrics.closeGlyphSize, scale: scale)
            if (closeGlyphLayer.contents as AnyObject?) !== (nextImage as AnyObject?) { closeGlyphLayer.contents = nextImage }
            // The `disc` treatment draws the fill while the x stands in for the status, so it reads as a button there.
            let disc = metrics.hoverCloseSwap == .disc && visibility.closeReplacesStatus
            let fill = ChromeHover.fillColor(.init(hovering: isCloseHovered || disc, pressed: isClosePressed))
            ChromeHover.paint(closeBackgroundLayer, fill, animated: animated, pressed: isClosePressed)
        }
    }

    func removeCloseLayers() {
        closeBackgroundLayer?.removeFromSuperlayer()
        closeGlyphLayer?.removeFromSuperlayer()
        closeBackgroundLayer = nil
        closeGlyphLayer = nil
        closeGlyphTint = nil
    }
}
