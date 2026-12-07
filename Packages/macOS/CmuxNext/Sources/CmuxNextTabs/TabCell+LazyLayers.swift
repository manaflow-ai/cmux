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
        themeScope.perform { badgeLayer.backgroundColor = badgeColor?.cgColor }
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
            closeGlyphLayer.removeAnimation(forKey: ColorTransition.layerKey)
            closeGlyphLayer.mask = nil
            closeGlyphLayer.backgroundColor = nil
            closeGlyphLayer.contentsScale = scale
            closeGlyphLayer.contents = TabPackIconCache.shared.image(name: .actionClose, tint: tint, size: metrics.closeGlyphSize, scale: scale)
            // The `disc` treatment draws the fill while the x stands in for the status, so it reads as a button there.
            let disc = metrics.hoverCloseSwap == .disc && visibility.closeReplacesStatus
            let fill = ChromeHover.fillColor(.init(hovering: isCloseHovered || disc, pressed: isClosePressed))
            ChromeHover.paint(closeBackgroundLayer, fill, animated: animated, pressed: isClosePressed, gate: Motion.tabs)
        }
    }

    func layoutCloseButton(closeRect: CGRect?, pill: CGRect, iconFrame: CGRect, midY: CGFloat, onPath: Bool, yielding: Bool) {
        let m = metrics
        if let closeRect {
            let appearing = !hasCloseLayers
            let wasHidden = appearing || (closeBackgroundLayer?.opacity ?? 0) == 0
            let (closeBackgroundLayer, closeGlyphLayer) = makeCloseLayers()
            closeFadeGeneration &+= 1
            // Match the sidebar workspace row's close button (`SidebarIconButton.rowClose`): a `closePlateSide` square
            // with its continuous proportional corner, centered on `closeRect`, kept inside the pill and clear of the icon.
            var plateSide = min(m.closePlateSide, pill.height, 2 * (pill.width - closeRect.midX))
            if visibility.showsIcon, iconFrame.maxX <= closeRect.minX { plateSide = min(plateSide, 2 * (closeRect.midX - iconFrame.maxX - 1)) }
            plateSide = max(closeRect.width, plateSide)
            let plate = CGRect(x: pixel(closeRect.midX - plateSide / 2), y: pixel(midY - plateSide / 2), width: plateSide, height: plateSide)
            closeBackgroundLayer.frame = plate
            closeBackgroundLayer.cornerRadius = min(m.closeCornerRadius, plateSide / 2)
            let glyphSide = min(m.closeGlyphSize, plateSide)
            let glyph = CGRect(x: pixel(plate.midX - glyphSide / 2), y: pixel(plate.midY - glyphSide / 2), width: glyphSide, height: glyphSide)
            closeGlyphLayer.frame = glyph
            if let mask = closeGlyphLayer.mask { mask.frame = CGRect(origin: .zero, size: glyph.size) }
            if onPath {
                for layer in [closeBackgroundLayer, closeGlyphLayer] as [CALayer] {
                    layer.removeAnimation(forKey: "opacity")
                    layer.opacity = 1
                }
            } else if wasHidden {
                if animatesCloseChange, Motion.tabs.duration(.hover) > 0 {
                    for layer in [closeBackgroundLayer, closeGlyphLayer] as [CALayer] {
                        Motion.tabs.set(layer, "opacity", to: Float(1), fade: .hover, from: appearing ? Float(0) : nil)
                    }
                } else {
                    for layer in [closeBackgroundLayer, closeGlyphLayer] as [CALayer] {
                        layer.removeAnimation(forKey: "opacity")
                        layer.opacity = 1
                    }
                }
            }
        } else if onPath {
            closeFadeGeneration &+= 1
            for layer in [closeBackgroundLayer, closeGlyphLayer].compactMap(\.self) {
                layer.removeAnimation(forKey: "opacity")
                layer.opacity = 0
            }
        } else if yielding, hasCloseLayers, closeBackgroundLayer?.opacity == 0 {
            // Crowded-tab recursive pass (`layoutParts(..., yielding: true)`): keep the fade-out started in pass 1.
            return
        } else if hasCloseLayers, animatesCloseChange, !isClosing, Motion.tabs.duration(.hoverOut) > 0 {
            closeFadeGeneration &+= 1
            let generation = closeFadeGeneration
            CATransaction.begin()
            CATransaction.setMainCompletion { [weak self] in
                guard let self, self.closeFadeGeneration == generation, self.closeButtonRect == nil else { return }
                self.removeCloseLayers()
            }
            for layer in [closeBackgroundLayer, closeGlyphLayer].compactMap(\.self) {
                Motion.tabs.set(layer, "opacity", to: Float(0), fade: .hoverOut)
            }
            CATransaction.commit()
        } else {
            removeCloseLayers()
        }
    }

    func removeCloseLayers() {
        closeFadeGeneration &+= 1
        closeBackgroundLayer?.removeAllAnimations()
        closeGlyphLayer?.removeAllAnimations()
        closeBackgroundLayer?.removeFromSuperlayer()
        closeGlyphLayer?.removeFromSuperlayer()
        closeBackgroundLayer = nil
        closeGlyphLayer = nil
        closeGlyphTint = nil
    }
}
