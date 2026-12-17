import AppKit
import CmuxNextDesign
import CmuxNextDesignTokens
import CmuxNextHomeModel

/// Debug Settings > Home > Chief surfaces on the list panel (Aziz 2026-12-16, a design prototype):
/// a look without glass drops the panel's blue wash, its lit rim and its glass tint, and draws the
/// panel as an opaque tone step (solid), a hairline on the window colour (outline), nothing at all
/// (flat) or an opaque card on a shadow (elevated). Glass keeps ``HomeSidebarGlass`` as it is. A
/// change of the choice reaches it through `HomeSidebarSplitView.followHomeTunables`.
extension HomeSidebarView {
    /// One tone step of the window colour, opaque: `amount` toward black in light, toward white in dark.
    func surfaceStep(_ amount: CGFloat) -> NSColor { // theme-scoped
        let base = performWithTheme { Palette.windowBackground }.withAlphaComponent(1)
        return base.blended(withFraction: amount, of: themeTokens.isDark ? .white : .black) ?? base
    }

    /// The panel in the chosen look; `glass` is the glass look's paint (its shadows reused by elevated).
    func applySurfaceStyle(_ glass: HomeSidebarGlass) {
        let style = HomeTunables.surfaceStyle.value
        let dark = themeTokens.isDark
        let isGlass = style == .glass
        wash.isHidden = !isGlass
        rim.isHidden = !isGlass
        guard let layer = panel.layer else { return }
        let pixel = 1 / max(1, window?.backingScaleFactor ?? 2)
        var shadows = glass
        shadows.shadowOpacities = (0, 0)
        switch style {
        case .glass:
            layer.borderWidth = 0
            return
        case .solid:
            layer.backgroundColor = surfaceStep(dark ? 0.06 : 0.04).cgColor
            layer.borderWidth = 0
        case .outline:
            layer.backgroundColor = surfaceStep(0).cgColor
            layer.borderWidth = pixel
            layer.borderColor = surfaceStep(dark ? 0.2 : 0.14).cgColor
        case .flat:
            layer.backgroundColor = nil
            layer.borderWidth = 0
        case .elevated:
            layer.backgroundColor = (dark ? surfaceStep(0.09) : .white).cgColor
            layer.borderWidth = dark ? 0 : pixel
            layer.borderColor = surfaceStep(0.07).cgColor
            shadows.shadowOpacities = dark ? (0.55, 0.4) : (0.14, 0.08)
        }
        panelShadow.apply(shadows)
    }

    /// The search capsule and the avatar-only list's circles in the chosen look (never the glass).
    func applySearchSurfaceStyle(editing: Bool) { // theme-scoped
        let style = HomeTunables.surfaceStyle.value
        guard style != .glass else { return }
        let dark = themeTokens.isDark
        let pixel = 1 / max(1, window?.backingScaleFactor ?? 2)
        let accent = Palette.accentFill
        searchCapsule.glass.isHidden = true
        let (fill, edge): (NSColor?, NSColor?) = switch style {
        case .glass: (nil, nil)
        case .solid: (surfaceStep(dark ? 0.14 : 0.08), nil)
        case .outline: (nil, editing ? accent : surfaceStep(dark ? 0.26 : 0.2))
        case .flat: (nil, nil)
        case .elevated: (surfaceStep(dark ? 0.03 : 0.05), editing ? accent.withAlphaComponent(0.6) : nil)
        }
        for layer in [searchCapsule.layer, searchDisc.layer, filterDisc.layer].compactMap(\.self) {
            layer.backgroundColor = fill?.cgColor
            layer.borderColor = edge?.cgColor
            layer.borderWidth = edge == nil ? 0 : pixel
        }
    }
}
