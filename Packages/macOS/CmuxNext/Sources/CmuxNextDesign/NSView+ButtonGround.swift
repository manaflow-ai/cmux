public import AppKit
import CmuxNextDesignTokens

extension NSView {
    /// The overlay surface (a dialog's card, a menu or a popover) this view draws on, if any.
    var enclosingOverlaySurface: OverlaySurfaceView? {
        var view = superview
        while let current = view {
            if let surface = current as? OverlaySurfaceView { return surface }
            view = current.superview
        }
        return nil
    }

    /// The theme of the menu panel this view sits on (``Glass/makeMenuPanel(content:cornerRadius:interactive:)``): the
    /// nearest overlay surface above it is at the menu level (``GlassMenuMaterial/level``). Nil off a menu panel. The ink
    /// fit to its glass also reads on the panel's opaque Reduce Transparency surface
    /// (``GlassMenuMaterial/ink(_:tokens:minimum:)``), so the material does not matter.
    var menuGlassTokens: ThemeTokens? {
        guard enclosingOverlaySurface?.tintLevel == GlassMenuMaterial.level else { return nil }
        return performWithTheme { ThemeContext.active ?? ThemeScope.app.tokens }
    }

    /// What a button at this place in the view tree sits on, as ``CmuxDialogButtonLook`` takes it (`card:`):
    /// an overlay's opaque popup surface (Reduce Transparency) exactly, a menu or popover's glass over any page,
    /// a dialog card under its scrim, or else the window, over the worst desktop when the window is see-through.
    /// Call it inside `performWithTheme` with that scope's tokens.
    ///
    /// On an opaque overlay the glass estimates are not under the button: fit to them as well, a Hot Dog Stand
    /// popover's gray Cancel read 2.62:1 on its red popup surface (NativeControlContrastAuditTests).
    func buttonGround(_ tokens: ThemeTokens) -> [ThemeRGB] {
        let lift = ChromeTunables.opaqueOverlayLift.value
        guard let surface = enclosingOverlaySurface, !surface.drawsNoMaterial else {
            return CmuxDialogButtonLook.windowSurfaces(tokens)
        }
        if surface.material == .opaque {
            // glass-opaque-allow: a contrast reference only (the surface the overlay paints under Reduce Transparency)
            let popup = tokens.opaqueOverlayFill(lift: lift)
            return [popup, popup, popup]
        }
        if surface.tone.style == .prompt { return CmuxDialogButtonLook.promptCardSurfaces(tokens, lift: lift) }
        return surface.tintLevel == .menu
            ? CmuxDialogButtonLook.menuCardSurfaces(tokens, lift: lift)
            : CmuxDialogButtonLook.cardSurfaces(tokens, lift: lift)
    }

    /// The theme ink at `ink`, moved toward its pole until it reads at `minimum` on every ground of the glass this view
    /// sits on (``buttonGround(_:)``: a menu's glass over the theme's window, a white and a black page), or nil off
    /// glass, where the theme's ink is fit to the page already. An icon button's secondary glyph on a popover read
    /// 1.71:1 over a black page (Rose Pine Dawn, NativeControlContrastAuditTests). Call it inside `performWithTheme`.
    func glassInk(_ ink: KeyPath<ThemeTokens, ThemeRGB>, minimum: Double) -> NSColor? {
        guard let surface = enclosingOverlaySurface, !surface.drawsNoMaterial, surface.material != .opaque else { return nil }
        let tokens = ThemeContext.active ?? ThemeScope.app.tokens
        let ground = buttonGround(tokens)
        return CmuxDialogButtonLook.readable(tokens[keyPath: ink].composited(over: ground[0]), over: ground, minimum: minimum).nsColor
    }

    /// The look of a cmux dialog button of `role` drawn by this view where it sits (``buttonGround(_:)``: an overlay's
    /// glass or opaque surface, a dialog card, else the window), in this view's theme scope: the default role is the
    /// theme's solid accent fill, the others the theme's gray, every title 4.5:1. For a button outside the dialog kit
    /// (the browser's prompt bar and error pages, `ChromeTextButton`) that draws the kit's look.
    public func dialogButtonLook(_ role: CmuxDialogButton.Role, state: CmuxDialogButtonLook.State = .rest,
                                 isEnabled: Bool = true) -> CmuxDialogButtonLook {
        performWithTheme {
            let tokens = ThemeContext.active ?? ThemeScope.app.tokens
            return CmuxDialogButtonLook(role: role, tokens: tokens, state: state, isEnabled: isEnabled, card: buttonGround(tokens))
        }
    }
}
