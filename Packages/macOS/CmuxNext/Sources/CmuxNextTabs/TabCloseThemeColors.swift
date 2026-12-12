import AppKit
import CmuxNextDesign
import CmuxNextIcons
import QuartzCore

/// A theme's close button colors on one tab (`appearance.tabClose.*`, `ThemeFlourishes.TabClose`):
/// the x rests in `from` and, under the pointer or held, takes the hover color, which also tints the
/// hover fill; an end left unset is the workspace-row default (secondary at rest, primary on hover,
/// `ChromeHover` fill). The x blends between them in the theme's color space at the tab bar's hover
/// pace (`Motion.tabs`: at once when motion is off). Only a tab whose strip has the colors set comes
/// here (`TabCell.applyCloseColors`); without them the tab keeps its own path.
struct TabCloseThemeColors {
    let cell: TabCell

    /// Paints the close button's x and hover fill.
    func apply(animated: Bool) {
        guard let background = cell.closeBackgroundLayer, let glyph = cell.closeGlyphLayer else { return }
        let colors = cell.metrics.closeColors
        cell.themeScope.perform {
            let hot = cell.isCloseHovered || cell.isClosePressed
            let defaultTint = hot ? Palette.textPrimary : Palette.textSecondary
            let hover = colors.to(dark: cell.themeScope.tokens.isDark)?.nsColor
            let tint = hot ? hover ?? defaultTint : colors.from?.nsColor ?? defaultTint
            cell.closeGlyphTint = tint
            let mask = glyph.mask ?? {
                let layer = CALayer()
                layer.actions = TabCell.noActions
                layer.contentsGravity = .resizeAspect
                glyph.mask = layer
                return layer
            }()
            mask.contentsScale = cell.scale
            mask.frame = CGRect(origin: .zero, size: glyph.bounds.size)
            mask.contents = TabPackIconCache.shared.image(name: .actionClose, tint: .black, size: cell.metrics.closeGlyphSize, scale: cell.scale)
            glyph.contents = nil
            let duration = animated ? Motion.tabs.duration(hot ? .hover : .hoverOut) : 0
            ColorTransition(enabled: duration > 0, duration: duration, space: colors.space).animate(glyph, to: tint.cgColor)
            // The `disc` treatment draws the fill while the x stands in for the status, as the tab's own path does.
            let disc = cell.metrics.hoverCloseSwap == .disc && cell.visibility.closeReplacesStatus
            let fill: NSColor? = if let hover, hot || disc {
                hover.withAlphaComponent(max(0, BrowserChromeTuning.value(.closeHoverOpacity) - (cell.isClosePressed ? 2 : 0)) / 100)
            } else {
                ChromeHover.fillColor(.init(hovering: cell.isCloseHovered || disc, pressed: cell.isClosePressed))
            }
            ChromeHover.paint(background, fill, animated: animated, pressed: cell.isClosePressed, gate: Motion.tabs)
        }
    }
}
