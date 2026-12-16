public import Foundation
public import CmuxNextDesignTokens

/// The one web theme (plans/cmux-next/windows.md, "One background token"):
/// the CSS custom properties every cmux web page reads, from the same
/// tokens as the native chrome. `--cmux-surface-background` is the page
/// background: the surface token in an opaque window, transparent over a
/// see-through window, where the window's one backdrop shows through.
///
/// Pages get ``bootstrapScript`` at document start (it defines
/// `window.cmuxTheme.apply(payload)` and makes `html` paint
/// `--cmux-surface-background` with `body` transparent) and
/// ``applyScript`` on load and on every theme change.
///
/// ```swift
/// webView.evaluateJavaScript(WebTheme(tokens).applyScript)
/// ```
public nonisolated struct WebTheme: Equatable, Sendable {
    /// `--cmux-*` name to CSS value.
    public let variables: [String: String]
    /// `dark` or `light`.
    public let colorScheme: String
    /// The macOS "Show scroll bars" setting as `overlay` or `legacy` (``SystemScrollers/pageValue``):
    /// `data-scrollers` on `<html>`, so pages with their own scrollers (Monaco, the diff and file
    /// tree libraries) show them at rest only for "Always".
    public let scrollers: String
    /// The terminal theme as hex (`type`, `background`, `foreground`, `palette` 0...15): pages
    /// color code from its ANSI palette (syntax-theme.ts), as the agent chat and Ghostty do. Its
    /// `fontFamily` is the terminal's face, which pages that show code draw it in (appearance.ts).
    public let terminal: Terminal
    /// `static` or `animated` (cx-sya4n): `data-status-indicators` on `<html>`, under which a
    /// page's stylesheets stop their status loops. Static under Reduce Motion or
    /// `appearance.statusIndicator.animation: "static"` (`StatusIndicatorConfig.isStatic`).
    public let statusIndicators: String
    /// `breathe`, `shimmer` or `spinner` (``StatusWorkingLook``): `data-working-look` on `<html>`,
    /// how a page draws agent work.
    public let workingLook: String
    /// `off`, `reduced` or `full` (``motionValue(_:)``): `data-cmux-motion` on `<html>`. Under
    /// `off` the bootstrap stylesheet makes every CSS transition and animation instant
    /// (`ui.animations.web` or the master switch `ui.animations.enabled` off).
    public let motion: String
    /// `lens`, `plain`, `spectrum` or `engine` (``GlassLensMode/current``, already `plain` under Reduce
    /// Transparency and Low Power Mode), or ``glassOff`` while `appearance.liquidGlass` is off:
    /// `data-glass` on `<html>`, which `.ui-glass` reads (`engine` is `lens` there, plus
    /// `data-glass-engine`).
    public let glass: String

    /// `glass` while `appearance.liquidGlass` is off: every web glass surface draws solid, with a
    /// hairline rim and no blur (webviews ui/glass/glass.css, `GLASS_OFF` in glassState.ts).
    public static let glassOff = "off"
    /// `current`, or ``glassLevelsPrevious`` while `appearance.previousGlass` is on:
    /// `data-glass-levels` on `<html>`, which webviews ui/glass/glass.css reads to draw the glass
    /// numbers from before the one glass system (design/glass-system.md). `current` removes it.
    public let glassLevels: String

    /// ``glassLevels`` while `appearance.previousGlass` is on.
    public static let glassLevelsPrevious = "previous"
    /// `antialiased` or `subpixel` (`appearance.fontSmoothing`, ``FontSmoothing``, with `auto`
    /// resolved to native text's smoothing by ``pageSmoothing(_:native:)``):
    /// `data-cmux-font-smoothing` on `<html>`. The bootstrap stylesheet sets
    /// `-webkit-font-smoothing` on every element over the page's own; the page script still takes
    /// `auto` (no rule, the page's own).
    public let fontSmoothing: String
    /// The filled personality slots (``ThemeDecorations/payload``): `data-cmux-decoration-<slot>` on
    /// `<html>`, which the page draws. Empty sends no `decorations` key at all.
    public let decorations: [String: String]
    /// The theme file's slot variants (``DesignSettings/themeSlots``, resolved by the daemon): the
    /// page's `window.cmuxTheme.current.slots` (webviews/src/slots/registry.ts). Empty sends no `slots` key.
    public let slots: [String: String]
    /// Wallpaper lighting is on and has a light (``WallpaperLight``): `data-wallpaper-light` on `<html>`, under which
    /// the glass reads the `--wl-*` variables this theme carries.
    public let wallpaperLight: Bool
    /// The `experiments.*` switches that are on, by name (``DesignSettings/experiments``):
    /// `window.cmuxExperimentSettings`, which webviews/src/experiments/hostSettings.ts maps to
    /// experiment arms, and a `cmux-experiment-settings` event when it changes. Empty sends no
    /// `experiments` key; the page then clears the switches.
    public let experiments: [String: Bool]
    /// `appearance.appFont` as the CSS stack the page's `--font-ui` takes (``appFontStack(_:)``), or
    /// empty for the system font. The bootstrap script puts it in its own `:root` rule, under the
    /// page's inline styles, so a chat Interface Font the person picked still wins in the chat.
    public let appFont: String
    /// `appearance.officialAgentIcons` (``DesignSettings/officialAgentIcons``): `data-agent-icons="official"`
    /// on `<html>` while on, under which every page's agent marks draw Claude Code's and Codex's own app marks
    /// (webviews shared/officialAgentIcons.ts). Off sends no `agentIcons` key and the attribute goes.
    public let officialAgentIcons: Bool

    /// The terminal colors a page highlights code with: the scope's opaque background and
    /// readable foreground, and its ANSI palette as the theme names it (the page lifts each
    /// slot only as far as it needs to read).
    public nonisolated struct Terminal: Equatable, Sendable {
        public let type: String
        public let background: String
        public let foreground: String
        public let palette: [String: String]
        /// The app's one highlight (`ThemeTokens.textSelection`: the terminal's selection color,
        /// `appearance.highlightColor` over it): code pages (diffs, Markdown code, the editor)
        /// select in it, as text fields and the rest of the page do.
        public let selectionBackground: String
        /// The terminal's font family (`DesignSettings.effectiveTerminalFontFamily`); nil when
        /// neither cmux.json nor the Ghostty config names one.
        public let fontFamily: String?
        /// Ghostty's configured fallback chain, after the selected family.
        public let fallbackFamilies: [String]

        init(_ tokens: ThemeTokens, fontFamily: String?, fallbackFamilies: [String]) {
            type = tokens.isDark ? "dark" : "light"
            background = WebTheme.hex(tokens.surfaceBackground)
            foreground = WebTheme.hex(tokens.textPrimary)
            palette = Dictionary(uniqueKeysWithValues: tokens.ansi.prefix(16).enumerated().map { (String($0.offset), WebTheme.hex($0.element)) })
            selectionBackground = WebTheme.hex(tokens.textSelection)
            self.fontFamily = fontFamily
            self.fallbackFamilies = fallbackFamilies
        }

        var json: [String: Any] {
            ["type": type, "background": background, "foreground": foreground, "palette": palette,
             "selectionBackground": selectionBackground, "fontFamily": fontFamily.map { $0 as Any } ?? NSNull(),
             "fallbackFamilies": fallbackFamilies]
        }
    }

    /// The page background (`--cmux-surface-background`) of a page made with these arguments, in the
    /// active scope: the surface's own background (`appearance.surfaces`) when it has one, else the
    /// surface token, opaque in an opaque window and clear over a material. A host asks it for what
    /// the page paints under its content (an agent page's saved picture, `PageImageBackground`).
    @MainActor
    public static func pageBackground(_ tokens: ThemeTokens, reduceTransparency: Bool = false, surface surfaceKind: SurfaceKind? = nil,
                                      backgrounds: SurfaceBackgrounds = ThemeScope.app.surfaceBackgrounds) -> ThemeRGB {
        let pageOpaque = WindowBackdrop.current(tokens, reduceTransparency: reduceTransparency).panesPaintBackground
        let surface = tokens.surfaceBackground
        let windowTint = WindowBackdrop.currentTint(tokens)
        return surfaceKind.flatMap { backgrounds.fill(for: $0, tokens: tokens, windowTint: windowTint) }
            ?? (pageOpaque ? surface.withAlpha(1) : surface.withAlpha(0))
    }

    /// - Parameter tokens: The theme tokens of the view's scope.
    /// - Parameter reduceTransparency: The user's Reduce Transparency setting.
    /// - Parameter surface: The surface the page is (agent chat, new tab
    ///   page): its background override (`appearance.surfaces`, R55)
    ///   replaces the page background. Nil: no override applies.
    /// - Parameter backgrounds: The per-surface overrides (the app's).
    /// - Parameter scrollers: `overlay` or `legacy`; nil reads the system setting.
    /// - Parameter app: The app theme the page's `--cmux-app-*` tokens come from: the store's
    ///   (`appearance.appTheme`) when it names one, else the scope's own (`tokens.app`).
    /// - Parameter glass: The glass mode pages draw; nil reads ``GlassLensMode/current``.
    @MainActor
    public init(_ tokens: ThemeTokens, reduceTransparency: Bool = false, surface surfaceKind: SurfaceKind? = nil,
                backgrounds: SurfaceBackgrounds = ThemeScope.app.surfaceBackgrounds, scrollers: String? = nil,
                app: AppTheme? = nil, glass: GlassLensMode? = nil) {
        let surface = tokens.surfaceBackground
        let windowTint = WindowBackdrop.currentTint(tokens)
        let page = Self.pageBackground(tokens, reduceTransparency: reduceTransparency, surface: surfaceKind, backgrounds: backgrounds)
        let cardMaterial = CardMaterial(tokens, lift: ChromeTunables.opaqueOverlayLift.value,
                                        minimumOpacity: ChromeTunables.cardOpacity.value)
        let tooltip = TooltipSurface(tokens, lift: ChromeTunables.opaqueOverlayLift.value)
        variables = [
            "--cmux-surface-background": Self.css(page),
            "--cmux-surface-token": Self.css(surface),
            // The tint the window lays natively over a picture or the desktop under a see-through
            // page (WindowBackdrop's tint opacity): a highlight fit to the page's surfaces measures
            // them over it (webviews ui/highlightContrast.ts `pageCanvases`), as the page cannot see it.
            "--cmux-window-tint": Self.css(tokens.windowBackground.withAlpha(windowTint)),
            // The page color made opaque (its own background over the theme's, if it has one),
            // for rings, pills and glyphs on fills that must hide what is under them.
            "--cmux-surface-solid": Self.css(surfaceKind.map {
                backgrounds.opaqueFill(for: $0, tokens: tokens, base: surface.withAlpha(1), windowTint: windowTint)
            } ?? surface.withAlpha(1)),
            // Reading pages (the Markdown viewer): clear over a picture (Window Glass's included),
            // which covers what is behind the window, so they show the App Theme's one veil like the
            // terminals; else the page color made opaque, so desktop text never reads through a
            // document (#30818).
            "--cmux-reading-background": Self.css(WindowBackdrop.current(tokens, reduceTransparency: reduceTransparency).hidesWhatIsBehind
                ? tokens.surfaceBackground.withAlpha(0) : tokens.surfaceBackground.withAlpha(1)),
            "--cmux-elevated-background": Self.css(tokens.elevatedBackground),
            // The solid surface of menus, popovers and tooltips (`--surface-popup`), the same
            // opaque fill as native overlays (`Palette.popupSurface`).
            "--cmux-popup-surface": Self.css(tokens.opaqueOverlayFill(lift: ChromeTunables.opaqueOverlayLift.value)),
            // The tooltip's frosted tint and its ink (`TooltipSurface`, the native tooltip's): the
            // popup surface at the least alpha that keeps the ink 4.5:1 over any backdrop, never
            // solid; the ink is the text unless a low-contrast theme needs it pushed.
            "--cmux-tooltip-tint": Self.css(tooltip.tint),
            "--cmux-tooltip-ink": Self.css(tooltip.ink),
            // Floating cards' material (`CardMaterial`, the native `makeOverlayPanel` cards and the
            // find pill): the popup surface, mostly opaque, at the least alpha that keeps primary
            // and secondary text 4.5:1 over any backdrop, and its rim.
            "--cmux-card-tint": Self.css(cardMaterial.tint),
            // A light theme over a picture: how much of the theme background a settled card lays under
            // its rows (``WindowBackdrop/cardLift(_:)``), 0 elsewhere. The Settings page mixes its card
            // fill by it, so the picture's colours stay behind the cards (Leo, 2026-12-11).
            "--cmux-picture-card-lift": String(format: "%.3f", WindowBackdrop.current(tokens, reduceTransparency: reduceTransparency).cardLift(tokens)),
            "--cmux-card-rim": Borders.drawsLines ? Self.css(cardMaterial.rim) : "transparent",
            // A menu's veil (``GlassMenuMaterial/webClear(for:)``) as the share a web menu's own glass lets through:
            // glass.css lays the menu tint at 100% - (100% - its level tint) × this, so a web menu is as much denser
            // as a native one, and its own inks read over any page.
            "--cmux-menu-clear": Self.menuClear(tokens),
            "--cmux-glass-ink-secondary": Self.glassInkSecondary(tokens),
            "--cmux-text": Self.css(tokens.textPrimary),
            "--cmux-text-secondary": Self.css(tokens.textSecondary),
            "--cmux-text-tertiary": Self.css(tokens.textTertiary),
            "--cmux-separator": Borders.drawsLines ? Self.css(tokens.separator) : "transparent",
            // The chrome's one divider (`Palette.chromeDivider`: the sidebar's edge, the split lines, the
            // tab row's divider), from this scope's tokens, so a page's lines match the native ones.
            "--cmux-chrome-divider": Self.chromeDivider(tokens, backgrounds: backgrounds),
            // The window sidebar's edge line at rest, so a page's hairlines can match it (Settings,
            // Lucas 2026-11-11): the chrome's divider, which the native edge draws.
            "--cmux-sidebar-line": Self.chromeDivider(tokens, backgrounds: backgrounds),
            // 1 where the native chrome draws folder tabs (the flush corner, its tone shade reading: Subtle
            // Tone), else 0 (One Color, or a picked chrome style that keeps its pills): a page's selected item
            // is a folder tab exactly when the native one is.
            "--cmux-chrome-tone": Self.drawsFolderTabs(tokens) ? "1" : "0",
            // The fill a selected item takes to join the content (the native folder tab,
            // `Palette.folderTabFill`): the page's surface under the tone, else none.
            "--cmux-folder-fill": Self.drawsFolderTabs(tokens) ? Self.css(page) : "transparent",
            // The window sidebar's own fill over the window's color, so a page's sidebar can match it
            // (Settings, Lucas 2026-11-12: Lawrence did not like a lighter one): the user's sidebar
            // color (`appearance.surfaces.sidebar`), else the separate chrome shade
            // (`appearance.sidebarSurface` separate), else none: by default the sidebar is the
            // window's own color, parted only by its line (`SidebarSurface.same`).
            "--cmux-sidebar-surface": Self.sidebarSurface(tokens, reduceTransparency: reduceTransparency, backgrounds: backgrounds, windowTint: windowTint),
            "--cmux-hover": Self.css(tokens.hoverFill),
            // A pressed row's fill (`Palette.pressedFill`, `PopupRowView`'s press), so a web menu row
            // pressed is the native one's.
            "--cmux-pressed": Self.css(tokens.pressedFill),
            "--cmux-selection": Self.css(tokens.selectionFill),
            // Selected text and the caret in the Ghostty config's colors (`selection-background`,
            // with `appearance.highlightColor` over it, and `cursor-color`). Without a readable
            // selection color, the same derived one as native text fields and the omnibar
            // (`Palette.textSelection`): one highlight app-wide (user 2026-10-28).
            "--cmux-text-selection": Self.css(tokens.textSelection),
            "--cmux-caret": Self.css(tokens.caret),
            // The accent and the glyphs on it (`ThemeTokens.accent`: the text color, or the
            // theme's own hue with appearance.accent).
            "--cmux-accent": Self.css(tokens.accent),
            "--cmux-on-accent": Self.css(tokens.onAccent),
            // A lit (pressed, on) control's glyph: the accent, never fainter than at rest (`ThemeTokens.litGlyph`).
            "--cmux-lit-glyph": Self.css(tokens.litGlyph),
            // The modal scrim (`Scrim`), the same as native dialogs'.
            "--cmux-scrim": Self.css(tokens.scrim),
        ].merging((app ?? ThemeScope.app.store.appTheme ?? tokens.app).cssVariables) { own, _ in own }
            // The sidebar cards' sizes at `sidebar.density` (the Updated card's page, 2026-11-01).
            .merging(SidebarRowTokens.current.card.cssVariables(pageZoom: DesignSettings.shared.uiScale)) { own, _ in own }
            // The sidebar's workspace row (height, corner, inset): Settings rows match it.
            .merging(SidebarRowTokens.current.rowCSSVariables(pageZoom: DesignSettings.shared.uiScale)) { own, _ in own }
            // Control corner radii and Shell / Connected Tab Sheet in-card chat header clearance (`WebTheme+ShellChrome.swift`).
            .merging(Self.chromeControlVariables) { own, _ in own }
            // The menu and popover look a theme file sets (`appearance.menu.*`, `appearance.popover.*`) as the
            // pages' look tokens (`--menu-*`, webviews/src/ui/README.md "Menu tokens a look sets", and
            // `--popover-*`): only the keys that are set, so an unset one leaves each page's own value.
            .merging(DesignSettings.shared.menuLook.webVariables) { own, _ in own }
            // Wallpaper lighting (glass.css WALLPAPER LIGHTING): the key window's light, empty while off.
            .merging(BackdropImageStore.shared.light.cssVariables) { own, _ in own }
        colorScheme = tokens.isDark ? "dark" : "light"
        let colors = ColorTransition.current
        transition = ["duration": colors.cssDuration, "easing": colors.cssEasing, "space": colors.space.rawValue]
        self.scrollers = scrollers ?? SystemScrollers.pageValue
        terminal = Terminal(tokens, fontFamily: DesignSettings.shared.effectiveTerminalFontFamily,
                            fallbackFamilies: DesignSettings.shared.terminalConfigFontFamilies)
        statusIndicators = !Motion.indicators.animatesLoops || DesignSettings.shared.statusIndicator.animation == .static ? "static" : "animated"
        workingLook = StatusWorkingLook.tunable.value.rawValue
        motion = Self.motionValue(Motion.web.policy)
        self.glass = DesignSettings.shared.liquidGlass ? (glass ?? .current).rawValue : Self.glassOff
        glassLevels = DesignSettings.shared.previousGlass ? Self.glassLevelsPrevious : "current"
        decorations = ThemeDecorations.current.payload
        slots = DesignSettings.shared.themeSlots
        fontSmoothing = Self.pageSmoothing(DesignSettings.shared.fontSmoothing, native: .chrome)
        wallpaperLight = BackdropImageStore.shared.light.pageStyle != nil
        experiments = DesignSettings.shared.pageExperiments
        appFont = Self.appFontStack(DesignSettings.shared.appFont)
        officialAgentIcons = DesignSettings.shared.officialAgentIcons
    }

    /// The system UI stack every page's `--font-ui` holds by default (schemas/type-scale/ui-font-pin.json).
    static let systemUIStack = "-apple-system, BlinkMacSystemFont, system-ui, sans-serif"

    /// `family` first, then the system font for any character it lacks; empty for nil or blank. The
    /// family is a validated name (no `"`, `#`, `=` or control characters); a backslash is escaped,
    /// so the name stays one CSS string.
    public static func appFontStack(_ family: String?) -> String {
        guard let name = family?.trimmingCharacters(in: .whitespaces), !name.isEmpty,
              !name.contains(where: { $0 == "\"" || $0.isNewline || $0 == "<" }) else { return "" }
        return "\"\(name.replacingOccurrences(of: "\\", with: "\\\\"))\", \(systemUIStack)"
    }

    /// `data-cmux-font-smoothing` for `setting`: an explicit choice as it is; ``FontSmoothing/auto``
    /// the smoothing native text draws with now (`native`, ``ProcessFontSmoothing/chrome``), so text
    /// on a page and native text beside it draw the same pixels (the Liquid Glass Parity matrix:
    /// WebKit text on glass is exact only with the same smoothing on both sides).
    public static func pageSmoothing(_ setting: FontSmoothing, native: ProcessFontSmoothing) -> String {
        guard setting == .auto else { return setting.rawValue }
        return native.smoothsStems ? FontSmoothing.subpixel.rawValue : FontSmoothing.antialiased.rawValue
    }

    /// `data-cmux-motion` for `policy`: `off` when the web category, the master switch or speed
    /// is off (the bootstrap stylesheet then ends every transition and animation at once),
    /// `reduced` under Reduce Motion, else `full`.
    public static func motionValue(_ policy: MotionPolicy) -> String {
        guard policy.categoryAnimates else { return "off" }
        return policy.reduceMotion ? "reduced" : "full"
    }

    /// The payload `window.cmuxTheme.apply` takes: `{variables, colorScheme, scrollers, terminal, statusIndicators, workingLook, motion, glass, fontSmoothing}`,
    /// `decorations` while a personality slot is filled, and `slots` while the theme file picks slot variants
    /// (`terminal.fontFamily` is null when the terminal has no named face).
    /// How the page's color variables move to new values (`appearance.colorTransition`, the same
    /// duration, curve and blend space as native): `{duration, easing, space}`.
    public let transition: [String: String]

    public var payloadJSON: String {
        var object: [String: Any] = ["variables": variables, "colorScheme": colorScheme, "scrollers": scrollers,
                                     "terminal": terminal.json, "transition": transition, "statusIndicators": statusIndicators,
                                     "workingLook": workingLook, "motion": motion, "glass": glass, "glassLevels": glassLevels, "fontSmoothing": fontSmoothing,
                                     "appFont": appFont]
        if !decorations.isEmpty { object["decorations"] = decorations }
        if !slots.isEmpty { object["slots"] = slots }
        if wallpaperLight { object["wallpaperLight"] = true }
        if !experiments.isEmpty { object["experiments"] = experiments }
        if officialAgentIcons { object["agentIcons"] = "official" }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return "{}" }
        return json
    }

    /// Applies this theme to a page that ran ``bootstrapScript``.
    public var applyScript: String { "window.cmuxTheme && window.cmuxTheme.apply(\(payloadJSON));" }

    /// Defines `window.cmuxTheme` (`apply(payload)` and `backdrop(partial)`, which merges into
    /// `window.cmuxBackdropState` and dispatches `cmux-backdrop`) and the page background rule.
    /// Install it at document start in every cmux-owned web view.
    public static let bootstrapScript = """
    (function () {
      if (window.cmuxTheme) return;
      var style = null;
      // appearance.fontSmoothing: antialiased or subpixel wins over every rule of the page (many set
      // antialiased); auto (no rule) leaves the page's own.
      function smoothing(mode, value) {
        var root = 'html[data-cmux-font-smoothing="' + mode + '"]';
        return root + ',' + root + ' *,' + root + ' *::before,' + root + ' *::after{-webkit-font-smoothing:' + value + ' !important}';
      }
      function ensureStyle() {
        if (style || !document.documentElement) return;
        style = document.createElement('style');
        style.id = 'cmux-theme';
        // ui.animations.web off (or the master switch off): every CSS transition and animation of
        // the page ends at once, so a page needs no code of its own to work with no motion.
        var still = 'html[data-cmux-motion="off"]', fill = 'var(--cmux-surface-background)';
        style.textContent = 'html{background:' + (window.cmuxSeeThroughPage ? 'linear-gradient(' + fill + ',' + fill + ')' : fill) + ' !important}' +
          'body{background:transparent !important}' +
          still + ' *,' + still + ' *::before,' + still + ' *::after,' + still +
          '{transition-duration:0s !important;transition-delay:0s !important;animation-duration:0s !important;' +
          'animation-delay:0s !important;animation-iteration-count:1 !important;scroll-behavior:auto !important}' +
          smoothing('antialiased', 'antialiased') + smoothing('subpixel', 'subpixel-antialiased');
        (document.head || document.documentElement).appendChild(style);
      }
      // appearance.colorTransition: every color variable is a registered <color>, so a theme or
      // workspace change transitions it (and everything that reads it) from the value on screen;
      // a quick second change retargets from the blend in flight. OKLab blends need non-legacy
      // color syntax (CSS Color 4 mixes two rgb() or hex values in sRGB). Code that reads computed
      // colors gets a second `cmux-theme` event once the blend ends.
      var registered = {};
      var applied = {};
      var transitionStyle = null;
      var appFontStyle = null;
      // A theme applied before <html> exists (Chromium new-document scripts), and the watch that
      // applies it, with the page background rule, once the parser inserts the root.
      var pendingPayload = null;
      var rootWatch = null;
      function awaitRoot() {
        if (rootWatch || !window.MutationObserver) return;
        rootWatch = new MutationObserver(function () {
          if (!document.documentElement) return;
          rootWatch.disconnect();
          rootWatch = null;
          ensureStyle();
          var payload = pendingPayload;
          pendingPayload = null;
          if (payload) window.cmuxTheme.apply(payload);
        });
        rootWatch.observe(document, { childList: true });
      }
      // rgb()/rgba() parsed without a regular expression: the literal stays free of backslashes
      // (Swift escapes), so the gallery runs the same script (webviews/dev-server/galleryHost.ts).
      function rgba(value) {
        var open = value.indexOf('('), close = value.lastIndexOf(')');
        if (value.slice(0, 3) !== 'rgb' || open < 3 || close !== value.length - 1) return null;
        var parts = value.slice(open + 1, close).split(',').map(function (p) { return Number(p.trim()); });
        if (parts.length < 3 || parts.length > 4 || parts.some(function (n) { return !isFinite(n); })) return null;
        return parts;
      }
      var hex = /^#([0-9a-f]{2})([0-9a-f]{2})([0-9a-f]{2})([0-9a-f]{2})?$/i;
      function colorValue(value, space) {
        if (space !== 'oklab') return value;
        var c = rgba(value);
        if (c) return 'color(srgb ' + (c[0] / 255) + ' ' + (c[1] / 255) + ' ' + (c[2] / 255) + ' / ' + (c[3] === undefined ? 1 : c[3]) + ')';
        var m = hex.exec(value);
        if (m) return 'color(srgb ' + (parseInt(m[1], 16) / 255) + ' ' + (parseInt(m[2], 16) / 255) + ' ' + (parseInt(m[3], 16) / 255) +
          ' / ' + (m[4] === undefined ? 1 : parseInt(m[4], 16) / 255) + ')';
        return value;
      }
      // The look tokens a theme file sends (--menu-*, --popover-*: MenuLook.webVariables) stay plain:
      // a registered <color> computes to its initial value once unset, so a page's fallback would never
      // apply again (unset is today's look).
      function isLookToken(name) { return name.indexOf('--menu-') === 0 || name.indexOf('--popover-') === 0; }
      function register(name, value) {
        if (registered[name] !== undefined) return registered[name];
        if (isLookToken(name)) return (registered[name] = false);
        var ok = !!(window.CSS && CSS.registerProperty && CSS.supports && value.indexOf('var(') < 0 && CSS.supports('color', value));
        if (ok) {
          try { CSS.registerProperty({ name: name, syntax: '<color>', inherits: true, initialValue: 'transparent' }); } catch (e) { ok = false; }
        }
        registered[name] = ok;
        return ok;
      }
      function setTransition(transition, names) {
        if (!transitionStyle) {
          transitionStyle = document.createElement('style');
          transitionStyle.id = 'cmux-theme-transition';
          (document.head || document.documentElement).appendChild(transitionStyle);
        }
        var duration = (transition && transition.duration) || '0ms';
        var text = names.length && duration !== '0ms'
          ? 'html{transition-property:' + names.join(',') + ';transition-duration:' + duration +
            ';transition-timing-function:' + ((transition && transition.easing) || 'ease-out') + '}'
          : '';
        // A rewrite restyles the whole document: only when the rule changed.
        if (transitionStyle.textContent !== text) transitionStyle.textContent = text;
      }
      function settled(payload) {
        var root = document.documentElement;
        var running = root.getAnimations ? root.getAnimations().filter(function (a) { return a.transitionProperty; }) : [];
        if (!running.length) return;
        Promise.allSettled(running.map(function (a) { return a.finished; })).then(function () {
          if (window.cmuxTheme.current === payload) window.dispatchEvent(new CustomEvent('cmux-theme', { detail: payload }));
        });
      }
      window.cmuxTheme = {
        current: null,
        apply: function (payload) {
          // The experiments.* switches (WebTheme.experiments), before the root wait: a page's modules
          // read them as they load. The event only when they changed.
          var switches = payload.experiments || {};
          if (JSON.stringify(switches) !== JSON.stringify(window.cmuxExperimentSettings || {})) {
            window.cmuxExperimentSettings = switches;
            window.dispatchEvent(new Event('cmux-experiment-settings'));
          }
          var root = document.documentElement;
          // Chromium runs new-document scripts before the parser makes <html>, so its document-start
          // apply finds no root. It waits for one (awaitRoot): registering every color first and then
          // throwing in setTransition left each one at its initial transparent, text and background.
          if (!root) {
            pendingPayload = payload;
            awaitRoot();
            return;
          }
          pendingPayload = null; // a theme applied since wins over one still waiting for the root
          ensureStyle();
          var first = window.cmuxTheme.current === null;
          var instant = first || document.hidden || root.hasAttribute('data-cmux-page-hidden');
          var space = payload.transition && payload.transition.space;
          var names = [];
          for (var key in payload.variables) if (register(key, payload.variables[key])) names.push(key);
          // The first theme of a page and updates while hidden show at once (no fade in from
          // transparent, and no frozen mid-transition color in a hidden WKWebView): the values
          // land with no transition, a style read commits them, then the transition turns on.
          if (instant) setTransition(null, names);
          for (var name in payload.variables) {
            var value = registered[name] ? colorValue(payload.variables[name], space) : payload.variables[name];
            // Only the variables that changed: an unchanged one restyles nothing.
            if (applied[name] === value) continue;
            applied[name] = value;
            root.style.setProperty(name, value);
          }
          // The look tokens are sent only while their key is set: one the last theme sent and this one
          // does not goes back to the page's own value (a look's stylesheet, else today's).
          for (var old in applied) {
            if (isLookToken(old) && !(old in payload.variables)) {
              delete applied[old];
              root.style.removeProperty(old);
            }
          }
          if (instant && names.length) getComputedStyle(root).getPropertyValue(names[0]);
          setTransition(payload.transition, names);
          root.style.colorScheme = payload.colorScheme;
          if (payload.scrollers) root.setAttribute('data-scrollers', payload.scrollers);
          if (payload.statusIndicators) root.setAttribute('data-status-indicators', payload.statusIndicators);
          if (payload.workingLook) root.setAttribute('data-working-look', payload.workingLook);
          if (payload.motion) root.setAttribute('data-cmux-motion', payload.motion);
          if (payload.glass) {
            // The glass engine (GlassLensMode.engine) is the lens to every glass rule, with its own renderer.
            root.setAttribute('data-glass', payload.glass === 'engine' ? 'lens' : payload.glass);
            if (payload.glass === 'engine') root.setAttribute('data-glass-engine', '');
            else root.removeAttribute('data-glass-engine');
          }
          if (payload.glassLevels === 'previous') root.setAttribute('data-glass-levels', 'previous');
          else if (payload.glassLevels) root.removeAttribute('data-glass-levels');
          if (payload.fontSmoothing) root.setAttribute('data-cmux-font-smoothing', payload.fontSmoothing);
          root.toggleAttribute('data-wallpaper-light', !!payload.wallpaperLight);
          // appearance.officialAgentIcons: agent marks draw Claude Code's and Codex's own app marks.
          if (payload.agentIcons === 'official') root.setAttribute('data-agent-icons', 'official');
          else root.removeAttribute('data-agent-icons');
          // appearance.appFont: one :root rule over the page's own --font-ui (desktop.css), under its
          // inline styles (a chat Interface Font the person picked). Empty: the page's own.
          var appFont = typeof payload.appFont === 'string' ? payload.appFont : '';
          if (appFont || appFontStyle) {
            if (!appFontStyle) {
              appFontStyle = document.createElement('style');
              appFontStyle.id = 'cmux-app-font';
              (document.head || document.documentElement).appendChild(appFontStyle);
            }
            var appFontRule = appFont ? ':root:root{--font-ui:' + appFont + '}' : '';
            if (appFontStyle.textContent !== appFontRule) appFontStyle.textContent = appFontRule;
          }
          // The filled personality slots (ThemeDecorations): one attribute per slot; a slot the
          // last theme filled and this one leaves empty loses its attribute.
          var decorations = payload.decorations || {};
          var lastDecorations = (window.cmuxTheme.current && window.cmuxTheme.current.decorations) || {};
          for (var slot in lastDecorations) if (!(slot in decorations)) root.removeAttribute('data-cmux-decoration-' + slot);
          for (var filled in decorations) root.setAttribute('data-cmux-decoration-' + filled, decorations[filled]);
          window.cmuxTheme.current = payload;
          window.dispatchEvent(new CustomEvent('cmux-theme', { detail: payload }));
          if (!instant) settled(payload);
        },
        // The wallpaper still the page's glass lenses (GlassBackdropFeed): each push carries only
        // what changed, merged over the last state, then `cmux-backdrop` tells the page.
        backdrop: function (partial) {
          var next = Object.assign({}, window.cmuxBackdropState || {});
          for (var field in partial) if (Object.prototype.hasOwnProperty.call(partial, field)) next[field] = partial[field];
          window.cmuxBackdropState = next;
          window.dispatchEvent(new Event('cmux-backdrop'));
        }
      };
      if (document.documentElement) ensureStyle(); else awaitRoot();
      // ui.animations.web off: script animations (Element.animate) and smooth scrolls end at once
      // too, which the stylesheet above cannot reach. One wrapper per prototype, read on each call,
      // so turning the switch back on restores them with no reload.
      function still() { return document.documentElement && document.documentElement.getAttribute('data-cmux-motion') === 'off'; }
      if (window.Element && Element.prototype.animate && !Element.prototype.animate.cmuxMotion) {
        var animate = Element.prototype.animate;
        var gated = function (keyframes, options) {
          if (!still()) return animate.call(this, keyframes, options);
          var timing = typeof options === 'number' || options == null ? {} : Object.assign({}, options);
          timing.duration = 0;
          timing.delay = 0;
          timing.endDelay = 0;
          timing.iterations = 1;
          return animate.call(this, keyframes, timing);
        };
        gated.cmuxMotion = true;
        Element.prototype.animate = gated;
      }
      function instant(original) {
        var gatedScroll = function (a, b) {
          if (still() && a && typeof a === 'object' && a.behavior) a = Object.assign({}, a, { behavior: 'instant' });
          return arguments.length > 1 ? original.call(this, a, b) : original.call(this, a);
        };
        gatedScroll.cmuxMotion = true;
        return gatedScroll;
      }
      ['scrollTo', 'scrollBy', 'scrollIntoView'].forEach(function (name) {
        if (window.Element && Element.prototype[name] && !Element.prototype[name].cmuxMotion) Element.prototype[name] = instant(Element.prototype[name]);
      });
      ['scrollTo', 'scrollBy'].forEach(function (name) {
        if (window[name] && !window[name].cmuxMotion) window[name] = instant(window[name]);
      });
    })();
    """

    /// `#rrggbb`, opaque (the alpha is dropped).
    static func hex(_ color: ThemeRGB) -> String {
        func channel(_ value: Double) -> Int { min(max(Int((value * 255).rounded()), 0), 255) }
        return String(format: "#%02x%02x%02x", channel(color.red), channel(color.green), channel(color.blue))
    }

    /// `--cmux-sidebar-surface`: the window sidebar's own fill over the window's color, as CSS.
    /// The native chrome draws folder tabs for `tokens`: the flush corner is on and its shade reads
    /// (`Palette.folderTabFill`'s test, in this scope's light or dark).
    @MainActor
    static func drawsFolderTabs(_ tokens: ThemeTokens) -> Bool {
        // In Shell and Connected Tab Sheet, Settings sits inside its own rounded content card with a
        // unified surface (`sidebarSurface == "transparent"`), so it uses pill selection rather than folder cutouts.
        guard !CornerFlush.isShellActive else { return false }
        return CornerFlush.current.isOn && Metrics.mainPaneChromeShade(isDark: tokens.isDark, tokens: tokens) >= Metrics.folderTabMinimumShade
    }

    @MainActor
    static func sidebarSurface(_ tokens: ThemeTokens, reduceTransparency: Bool = false,
                               backgrounds: SurfaceBackgrounds, windowTint: Double) -> String {
        if let fill = backgrounds.fill(for: .sidebar, tokens: tokens, windowTint: windowTint) { return css(fill) }
        // In Shell and Connected Tab Sheet, Settings sits inside its own rounded content card; keep its sidebar
        // on the card's surface instead of painting a second nested slab inside the card.
        if CornerFlush.isShellActive { return "transparent" }
        let isFrosted = !WindowBackdrop.current(tokens, reduceTransparency: reduceTransparency).panesPaintBackground && !reduceTransparency
        let shade = Metrics.mainPaneChromeShade(isDark: tokens.isDark, tokens: tokens, frosted: isFrosted)
        // Match MainPaneChromeShadeView / Metrics.chromeFrameInk: black recess over dark wallpapers or when
        // drawsInkFrame is off, otherwise Subtle Tone's theme ink.
        let ink = (Metrics.drawsInkFrame && !(isFrosted && tokens.isDark))
            ? tokens.textPrimary : ThemeRGB(red: 0, green: 0, blue: 0, alpha: 1)
        return shade > 0 ? css(ink.withAlpha(Double(shade))) : "transparent"
    }

    /// `--cmux-chrome-divider`: `Palette.chromeDivider` for `tokens`, as CSS: the split divider's color
    /// override when set, else the separator with its alpha × `chrome.dividerStrength`; none under
    /// `appearance.borders` none.
    @MainActor
    static func chromeDivider(_ tokens: ThemeTokens, backgrounds: SurfaceBackgrounds) -> String {
        guard Borders.drawsLines else { return "transparent" }
        let separator = tokens.separator
        let base = separator.withAlpha(min(1, separator.alpha * ChromeTunables.dividerStrength.value))
        return css(backgrounds.dividerLine(base: base) ?? base)
    }

    /// The inputs of the page theme that no theme change pushes: `appearance.borders`, `appearance.fontSmoothing`, `appearance.appFont`,
    /// `appearance.officialAgentIcons`,
    /// `appearance.liquidGlass`, `appearance.previousGlass`, the divider
    /// strength (`--cmux-chrome-divider`), the menu look (`appearance.menu.*`), the title area's tone and contrast and the chrome shade they
    /// make (`--cmux-sidebar-surface`, `--cmux-chrome-tone`, `--cmux-folder-fill`). The app repaints
    /// every page when one changes (`AppServices.observeBorders`).
    @MainActor
    public static var pushInputs: [String] {
        let design = DesignSettings.shared
        return [Borders.current.mode.rawValue, design.fontSmoothing.rawValue, design.appFont ?? "", "\(design.officialAgentIcons)", "\(design.liquidGlass)", "\(design.previousGlass)", "\(design.menuLook)", "\(ChromeTunables.dividerStrength.value)", design.effectiveTitleAreaTone.rawValue,
                "\(design.titleAreaContrast)", CornerFlush.current.rawValue, TabLayoutStyle.current.rawValue,
                "\(Metrics.mainPaneChromeShade(isDark: false, frosted: false))", "\(Metrics.mainPaneChromeShade(isDark: true, frosted: false))",
                "\(Metrics.mainPaneChromeShade(isDark: false, frosted: true))", "\(Metrics.mainPaneChromeShade(isDark: true, frosted: true))"]
    }

    /// The glass secondary ink's share of the text as a color-mix percentage (``GlassMenuMaterial/webSecondaryInk(for:)``).
    static func glassInkSecondary(_ tokens: ThemeTokens) -> String {
        "\(Int((GlassMenuMaterial.webSecondaryInk(for: tokens) * 100).rounded()))%"
    }

    /// `--cmux-menu-clear` for `tokens` (``GlassMenuMaterial/webClear(for:)``), to 3 decimals: 1 where the theme keeps
    /// the 40% veil, 1/6 at the 90% cap.
    static func menuClear(_ tokens: ThemeTokens) -> String {
        String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), GlassMenuMaterial.webClear(for: tokens))
    }

    /// `rgba(r, g, b, a)` with 0-255 channels.
    public static func css(_ color: ThemeRGB) -> String {
        func channel(_ value: Double) -> Int { Int((value * 255).rounded()) }
        return "rgba(\(channel(color.red)), \(channel(color.green)), \(channel(color.blue)), \(cssAlpha(color.alpha)))"
    }

    /// `alpha` as the 8-bit alpha the native layer draws (round(alpha x 255) / 255), written to 3 decimals, which
    /// every engine reads back as that same 8-bit value. Before, an alpha on a half step (0.1 x 255 = 25.5, the
    /// light theme's pressed row) drew 26/255 natively and 25/255 in WebKit, a level apart over the whole row
    /// (Liquid Glass Parity, fleet step e573c84a).
    static func cssAlpha(_ alpha: Double) -> Double {
        ((alpha * 255).rounded() / 255 * 1000).rounded() / 1000
    }

    /// `color` as pages read it from `css`: each channel and the alpha rounded to 8 bits.
    public static func cssRounded(_ color: ThemeRGB) -> ThemeRGB {
        func channel(_ value: Double) -> Double { (value * 255).rounded() / 255 }
        return ThemeRGB(red: channel(color.red), green: channel(color.green), blue: channel(color.blue),
                        alpha: cssAlpha(color.alpha))
    }
}
