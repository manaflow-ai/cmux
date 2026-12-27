import CmuxNextCompat
import CmuxNextDesign
import Foundation
import WebKit

/// The page's theme (`window.cmuxAcpmuxBridge.applyTheme`, the TypeScript
/// `AgentSessionTheme`) derived from the Ghostty-based `ThemeTokens`, so the
/// pane matches the terminal and chrome. No blue accent (REWRITE.md visual
/// rules): the accent is `ThemeTokens.accent` (the foreground, or the theme's
/// own hue with `appearance.accent`) and its soft form the selection fill;
/// `accentText` is the opaque background (the page's base) and `onAccent`
/// the glyphs on a filled accent. The one hue is `highlight`, the theme's own
/// ANSI blue, for the primary action. `palette` is the terminal's 16 ANSI
/// colors, which the page's syntax colors use (`--agent-ansi-N`), each lifted
/// to text contrast over the code card (the elevated surface): terminals
/// tolerate a dim yellow on white that code text can't.
enum AgentPaneTheme {
    /// `motion` is the web category's policy without live resize: the page keeps these tokens
    /// after a drag ends.
    static func values(_ tokens: ThemeTokens, motion: MotionPolicy = Motion.web.policy,
                       surface: SurfaceKind = .agentPane) -> [String: any Sendable] {
        AgentPaneTunables.followTurnActionsPlacement()
        let page = pageColor(tokens, surface: surface)
        var opaquePage = tokens.contentBackground
        opaquePage.alpha = 1
        var values: [String: any Sendable] = [
            "isDark": tokens.isDark,
            "pageBackground": css(page),
            "surfaceBackground": css(page),
            "surfaceElevatedBackground": css(tokens.elevatedBackground),
            // The field sits on the page; it adds only the hover tint, so a
            // translucent window's backdrop shows through it as much as
            // through the terminal.
            "inputBackground": css(tokens.hoverFill),
            // appearance.borders none: every border in the page is transparent.
            "border": Borders.drawsLines ? css(tokens.separator) : "transparent",
            "borderStrong": Borders.drawsLines ? css(tokens.paneBorder) : "transparent",
            // The page's own edges (composer, menus, code and tool cards) are
            // mixed from the text color, so it also gets the mode itself.
            "borders": Borders.current.mode.rawValue,
            // Transcript response focus outlines follow the same optional focus-ring setting.
            "focusRingEnabled": DesignSettings.shared.focusRing.enabled,
            // appearance.agentSignature: the running line draws the agent's dot glyph (off by default).
            "agentSignature": DesignSettings.shared.agentSignature,
            // Debug Settings agentPane.debug.turnActionsPlacement, pushed with the theme so open
            // transcript footers follow the setting without reloading the page.
            "turnActionsPlacement": AgentPaneTunables.turnActionsPlacement.value.rawValue,
            "text": css(tokens.textPrimary),
            "mutedText": css(tokens.textSecondary),
            "softText": css(tokens.textTertiary),
            // The tool rows' ink never drops below text contrast (ThemeTokens.toolRowInkFloor), in whole percent.
            "toolRowInkFloor": "\(Int((tokens.toolRowInkFloor * 100).rounded(.up)))%",
            "accent": css(tokens.accent),
            "onAccent": css(tokens.onAccent),
            "accentSoft": css(tokens.selectionFill),
            "litGlyph": css(tokens.litGlyph),
            "accentText": css(opaquePage),
            "danger": css(tokens.danger),
            "warning": css(tokens.attention),
            "success": css(tokens.success),
            "highlight": css(tokens.highlight),
            "highlightText": css(tokens.highlightText),
            "shadow": css(tokens.shadow),
            "palette": tokens.ansi.prefix(16).map { color in
                css(ThemeTokens.readable(color, over: tokens.elevatedBackground, minimum: ThemeTokens.minimumTextContrast))
            },
            // The page's hover fills, focus rings, menu fades and moves (`--agent-motion-*`), in
            // seconds after ui.animationSpeed and Reduce Motion, so they pace with the chrome.
            "motion": [
                "hover": motion.duration(MotionFade.hover),
                "hoverOut": motion.duration(MotionFade.hoverOut),
                "focus": motion.duration(MotionFade.focus),
                "fadeIn": motion.duration(MotionFade.fadeIn),
                "fadeOut": motion.duration(MotionFade.fadeOut),
                "move": motion.duration(MotionSpring.move),
            ],
            // Static status indicators, or Reduce Motion (cx-sya4n): the page stops its status
            // loops and draws a shape per state (`data-status-indicators`).
            "statusIndicators": motion.reduceMotion || DesignSettings.shared.statusIndicator.animation == .static ? "static" : "animated",
            // How agent work shows on the transcript's running rows (`data-working-look`).
            "workingLook": StatusWorkingLook.tunable.value.rawValue,
            // appearance.homeCardStyle: how Home's and the New Tab page's cards draw (`data-home-cards`).
            "homeCardStyle": DesignSettings.shared.homeCardStyle.rawValue,
        ]
        // The theme file's slot variants as the daemon resolved them (theme.ts configureThemeSlots);
        // none sends no `slots` key, so every slot keeps its default.
        let slots = DesignSettings.shared.themeSlots
        if !slots.isEmpty { values["slots"] = slots }
        return values
    }

    /// The page's background: the content background where panes paint it
    /// (an opaque window), clear where the window root paints the one
    /// translucent sheet (`WindowBackdrop`), as the terminal leaves it.
    /// Clear on the New Tab page, which its pane backs.
    /// With the user's background for `surface` (`appearance.surfaces`,
    /// R55) it is clear: the document root paints that override once
    /// (`WebTheme`), and translucent layers must not stack on it.
    static func pageColor(_ tokens: ThemeTokens, surface: SurfaceKind = .agentPane,
                          backgrounds: SurfaceBackgrounds = ThemeScope.app.surfaceBackgrounds) -> ThemeRGB {
        if backgrounds.fill(for: surface, tokens: tokens) != nil { return tokens.surfaceBackground.withAlpha(0) }
        // The New Tab page is transparent: its pane paints the window's background under it (cx-tcju).
        if surface == .newTabPage { return tokens.surfaceBackground.withAlpha(0) }
        return WindowBackdrop.current(tokens).panesPaintBackground ? tokens.surfaceBackground.withAlpha(1) : tokens.surfaceBackground.withAlpha(0)
    }

    /// The color WebKit shows behind and around the page, the same as the
    /// page's own (`WebKitTab` leaves it clear in a translucent window too).
    static func underPageColor(_ tokens: ThemeTokens, surface: SurfaceKind = .agentPane) -> ThemeRGB {
        pageColor(tokens, surface: surface)
    }

    /// `rgba(r, g, b, a)` with 0-255 channels.
    static func css(_ color: ThemeRGB) -> String {
        func channel(_ value: Double) -> Int { Int((value * 255).rounded()) }
        let alpha = (color.alpha * 1000).rounded() / 1000
        return "rgba(\(channel(color.red)), \(channel(color.green)), \(channel(color.blue)), \(alpha))"
    }

    private nonisolated struct MotionDurations: Encodable {
        let hover: Double
        let hoverOut: Double
        let focus: Double
        let fadeIn: Double
        let fadeOut: Double
        let move: Double
    }

    private nonisolated struct BridgePayload: Encodable {
        let isDark: Bool
        let pageBackground: String
        let surfaceBackground: String
        let surfaceElevatedBackground: String
        let inputBackground: String
        let border: String
        let borderStrong: String
        let borders: String
        let focusRingEnabled: Bool
        let agentSignature: Bool
        let turnActionsPlacement: String
        let text: String
        let mutedText: String
        let softText: String
        let toolRowInkFloor: String
        let accent: String
        let onAccent: String
        let accentSoft: String
        let litGlyph: String
        let accentText: String
        let danger: String
        let warning: String
        let success: String
        let highlight: String
        let highlightText: String
        let shadow: String
        let palette: [String]
        let motion: MotionDurations
        let statusIndicators: String
        let workingLook: String
        let homeCardStyle: String
        let slots: [String: String]?

        func encodedJSON() -> String? {
            guard let data = try? JSONCoders.encodeSorted(self) else { return nil }
            return String(decoding: data, as: UTF8.self)
        }
    }

    private static func payload(_ tokens: ThemeTokens, motion: MotionPolicy = Motion.web.policy,
                                surface: SurfaceKind = .agentPane) -> BridgePayload {
        AgentPaneTunables.followTurnActionsPlacement()
        let page = pageColor(tokens, surface: surface)
        var opaquePage = tokens.contentBackground
        opaquePage.alpha = 1
        let pageCSS = css(page)
        let slots = DesignSettings.shared.themeSlots
        return BridgePayload(
            isDark: tokens.isDark,
            pageBackground: pageCSS,
            surfaceBackground: pageCSS,
            surfaceElevatedBackground: css(tokens.elevatedBackground),
            inputBackground: css(tokens.hoverFill),
            border: Borders.drawsLines ? css(tokens.separator) : "transparent",
            borderStrong: Borders.drawsLines ? css(tokens.paneBorder) : "transparent",
            borders: Borders.current.mode.rawValue,
            focusRingEnabled: DesignSettings.shared.focusRing.enabled,
            agentSignature: DesignSettings.shared.agentSignature,
            turnActionsPlacement: AgentPaneTunables.turnActionsPlacement.value.rawValue,
            text: css(tokens.textPrimary),
            mutedText: css(tokens.textSecondary),
            softText: css(tokens.textTertiary),
            toolRowInkFloor: "\(Int((tokens.toolRowInkFloor * 100).rounded(.up)))%",
            accent: css(tokens.accent),
            onAccent: css(tokens.onAccent),
            accentSoft: css(tokens.selectionFill),
            litGlyph: css(tokens.litGlyph),
            accentText: css(opaquePage),
            danger: css(tokens.danger),
            warning: css(tokens.attention),
            success: css(tokens.success),
            highlight: css(tokens.highlight),
            highlightText: css(tokens.highlightText),
            shadow: css(tokens.shadow),
            palette: tokens.ansi.prefix(16).map { color in
                css(ThemeTokens.readable(color, over: tokens.elevatedBackground, minimum: ThemeTokens.minimumTextContrast))
            },
            motion: MotionDurations(
                hover: motion.duration(MotionFade.hover),
                hoverOut: motion.duration(MotionFade.hoverOut),
                focus: motion.duration(MotionFade.focus),
                fadeIn: motion.duration(MotionFade.fadeIn),
                fadeOut: motion.duration(MotionFade.fadeOut),
                move: motion.duration(MotionSpring.move)
            ),
            statusIndicators: motion.reduceMotion || DesignSettings.shared.statusIndicator.animation == .static ? "static" : "animated",
            workingLook: StatusWorkingLook.tunable.value.rawValue,
            homeCardStyle: DesignSettings.shared.homeCardStyle.rawValue,
            slots: slots.isEmpty ? nil : slots
        )
    }

    /// The script that applies `tokens` to a loaded page.
    static func script(_ tokens: ThemeTokens, surface: SurfaceKind = .agentPane) -> String? {
        guard let json = payload(tokens, surface: surface).encodedJSON() else { return nil }
        // The shared web theme first (`--cmux-*`, the page background), then
        // the pane's own bridge.
        return webTheme(tokens, surface: surface).applyScript + "window.cmuxAcpmuxBridge?.applyTheme(\(json));"
    }

    /// The shared web theme of `surface`. The New Tab page is transparent (the page background
    /// rule paints nothing) unless `appearance.surfaces.newTabPage` gives it a background: its
    /// pane backs it with the window's own background, as it backs a terminal (cx-tcju).
    @MainActor static func webTheme(_ tokens: ThemeTokens, surface: SurfaceKind,
                                    backgrounds: SurfaceBackgrounds = ThemeScope.app.surfaceBackgrounds) -> WebTheme {
        WebTheme(tokens, surface: surface, backgrounds: pageBackgrounds(tokens, surface: surface, backgrounds: backgrounds))
    }

    /// What the page of `surface` paints under its content, as ``webTheme(_:surface:backgrounds:)``
    /// gives it (`--cmux-surface-background`), in the active scope. Opaque only when the page hides
    /// everything under it, so a picture of it needs no alpha (`PageImageBackground`).
    @MainActor static func pageBackground(_ tokens: ThemeTokens, surface: SurfaceKind,
                                          backgrounds: SurfaceBackgrounds = ThemeScope.app.surfaceBackgrounds) -> ThemeRGB {
        WebTheme.pageBackground(tokens, surface: surface, backgrounds: pageBackgrounds(tokens, surface: surface, backgrounds: backgrounds))
    }

    /// Marker on legacy WebKit document-start theme scripts so ``refreshLegacyDocumentStartTheme``
    /// replaces only it without disturbing other user scripts on theme or surface changes.
    static let legacyDocumentStartThemeMarker = "/*cmux-legacy-doc-theme*/"

    /// Installs or replaces the surface-aware document-start theme script on a legacy `WKWebView` so
    /// first load and reloads never flash an opaque or stale theme.
    @MainActor static func refreshLegacyDocumentStartTheme(in webView: WKWebView, tokens: ThemeTokens,
                                                           surface: SurfaceKind, backgrounds: SurfaceBackgrounds) {
        let controller = webView.configuration.userContentController
        let source = legacyDocumentStartThemeMarker + webTheme(tokens, surface: surface, backgrounds: backgrounds).applyScript
        let existing = controller.userScripts
        if existing.contains(where: { $0.source == source }) { return }
        let kept = existing.filter { !$0.source.hasPrefix(legacyDocumentStartThemeMarker) }
        if kept.count != existing.count {
            controller.removeAllUserScripts()
            for script in kept { controller.addUserScript(script) }
        }
        controller.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    }

    /// `backgrounds` as the page of `surface` gets them: the New Tab page is clear unless it has its own.
    private static func pageBackgrounds(_ tokens: ThemeTokens, surface: SurfaceKind, backgrounds: SurfaceBackgrounds) -> SurfaceBackgrounds {
        var backgrounds = backgrounds
        if surface == .newTabPage, backgrounds[.newTabPage] == nil {
            backgrounds.overrides[.newTabPage] = SurfaceBackground(color: tokens.surfaceBackground.withAlpha(0))
        }
        return backgrounds
    }
}
