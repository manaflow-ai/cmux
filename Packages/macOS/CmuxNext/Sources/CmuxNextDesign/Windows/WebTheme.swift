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
/// The theme is made in Rust (cmux-design-core `theme.webTheme`, src/theme/web): this side reads
/// the tokens, the settings and the values other Swift types still answer (the window backdrop,
/// the per-surface backgrounds, the card and tooltip materials, the chrome shade, the sidebar
/// sizes), and the core picks every variable and attribute and writes the payload and the script.
///
/// ```swift
/// webView.evaluateJavaScript(WebTheme(tokens).applyScript)
/// ```
public nonisolated struct WebTheme: Equatable, Sendable, Decodable {
    /// `--cmux-*` name to CSS value.
    public private(set) var variables: [String: String] = [:]
    /// `dark` or `light`.
    public private(set) var colorScheme = "light"
    /// The macOS "Show scroll bars" setting as `overlay` or `legacy` (``SystemScrollers/pageValue``):
    /// `data-scrollers` on `<html>`, so pages with their own scrollers (Monaco, the diff and file
    /// tree libraries) show them at rest only for "Always".
    public private(set) var scrollers = "overlay"
    /// The terminal theme as hex (`type`, `background`, `foreground`, `palette` 0...15): pages
    /// color code from its ANSI palette (syntax-theme.ts), as the agent chat and Ghostty do. Its
    /// `fontFamily` is the terminal's face, which pages that show code draw it in (appearance.ts).
    public private(set) var terminal = Terminal()
    /// `static` or `animated` (cx-sya4n): `data-status-indicators` on `<html>`, under which a
    /// page's stylesheets stop their status loops. Static under Reduce Motion or
    /// `appearance.statusIndicator.animation: "static"` (`StatusIndicatorConfig.isStatic`).
    public private(set) var statusIndicators = "animated"
    /// `breathe`, `shimmer` or `spinner` (``StatusWorkingLook``): `data-working-look` on `<html>`,
    /// how a page draws agent work.
    public private(set) var workingLook = ""
    /// `off`, `reduced` or `full` (``motionValue(_:)``): `data-cmux-motion` on `<html>`. Under
    /// `off` the bootstrap stylesheet makes every CSS transition and animation instant
    /// (`ui.animations.web` or the master switch `ui.animations.enabled` off).
    public private(set) var motion = "full"
    /// `lens`, `plain`, `spectrum` or `engine` (``GlassLensMode/current``, already `plain` under Reduce
    /// Transparency and Low Power Mode), or ``glassOff`` while `appearance.liquidGlass` is off:
    /// `data-glass` on `<html>`, which `.ui-glass` reads (`engine` is `lens` there, plus
    /// `data-glass-engine`).
    public private(set) var glass = WebTheme.glassOff

    /// `glass` while `appearance.liquidGlass` is off: every web glass surface draws solid, with a
    /// hairline rim and no blur (webviews ui/glass/glass.css, `GLASS_OFF` in glassState.ts).
    public static let glassOff = "off"
    /// `current`, or ``glassLevelsPrevious`` while `appearance.previousGlass` is on:
    /// `data-glass-levels` on `<html>`, which webviews ui/glass/glass.css reads to draw the glass
    /// numbers from before the one glass system (design/glass-system.md). `current` removes it.
    public private(set) var glassLevels = "current"

    /// ``glassLevels`` while `appearance.previousGlass` is on.
    public static let glassLevelsPrevious = "previous"
    /// `antialiased` or `subpixel` (`appearance.fontSmoothing`, ``FontSmoothing``, with `auto`
    /// resolved to native text's smoothing by ``pageSmoothing(_:native:)``):
    /// `data-cmux-font-smoothing` on `<html>`. The bootstrap stylesheet sets
    /// `-webkit-font-smoothing` on every element over the page's own; the page script still takes
    /// `auto` (no rule, the page's own).
    public private(set) var fontSmoothing = "antialiased"
    /// The filled personality slots (``ThemeDecorations/payload``): `data-cmux-decoration-<slot>` on
    /// `<html>`, which the page draws. Empty sends no `decorations` key at all.
    public private(set) var decorations: [String: String] = [:]
    /// The theme file's slot variants (``DesignSettings/themeSlots``, resolved by the daemon): the
    /// page's `window.cmuxTheme.current.slots` (webviews/src/slots/registry.ts). Empty sends no `slots` key.
    public private(set) var slots: [String: String] = [:]
    /// Wallpaper lighting is on and has a light (``WallpaperLight``): `data-wallpaper-light` on `<html>`, under which
    /// the glass reads the `--wl-*` variables this theme carries.
    public private(set) var wallpaperLight = false
    /// The `experiments.*` switches that are on, by name (``DesignSettings/experiments``):
    /// `window.cmuxExperimentSettings`, which webviews/src/experiments/hostSettings.ts maps to
    /// experiment arms, and a `cmux-experiment-settings` event when it changes. Empty sends no
    /// `experiments` key; the page then clears the switches.
    public private(set) var experiments: [String: Bool] = [:]
    /// `appearance.appFont` as the CSS stack the page's `--font-ui` takes (``appFontStack(_:)``), or
    /// empty for the system font. The bootstrap script puts it in its own `:root` rule, under the
    /// page's inline styles, so a chat Interface Font the person picked still wins in the chat.
    public private(set) var appFont = ""
    /// How the page's color variables move to new values (`appearance.colorTransition`, the same
    /// duration, curve and blend space as native): `{duration, easing, space}`.
    public private(set) var transition: [String: String] = [:]

    /// The payload `window.cmuxTheme.apply` takes: `{variables, colorScheme, scrollers, terminal, statusIndicators, workingLook, motion, glass, fontSmoothing}`,
    /// `decorations` while a personality slot is filled, and `slots` while the theme file picks slot variants
    /// (`terminal.fontFamily` is null when the terminal has no named face).
    public private(set) var payloadJSON = "{}"

    /// Applies this theme to a page that ran ``bootstrapScript``.
    public private(set) var applyScript = ""

    private enum CodingKeys: String, CodingKey {
        case variables, colorScheme, scrollers, terminal, statusIndicators, workingLook, motion, glass,
             glassLevels, fontSmoothing, decorations, slots, wallpaperLight, experiments, appFont, transition
    }

    /// The terminal colors a page highlights code with: the scope's opaque background and
    /// readable foreground, and its ANSI palette as the theme names it (the page lifts each
    /// slot only as far as it needs to read).
    public nonisolated struct Terminal: Equatable, Sendable, Decodable {
        public private(set) var type = "light"
        public private(set) var background = ""
        public private(set) var foreground = ""
        public private(set) var palette: [String: String] = [:]
        /// The app's one highlight (`ThemeTokens.textSelection`: the terminal's selection color,
        /// `appearance.highlightColor` over it): code pages (diffs, Markdown code, the editor)
        /// select in it, as text fields and the rest of the page do.
        public private(set) var selectionBackground = ""
        /// The terminal's font family (`DesignSettings.effectiveTerminalFontFamily`); nil when
        /// neither cmux.json nor the Ghostty config names one.
        public private(set) var fontFamily: String?
        /// Ghostty's configured fallback chain, after the selected family.
        public private(set) var fallbackFamilies: [String] = []
    }

    /// Defines `window.cmuxTheme` (`apply(payload)` and `backdrop(partial)`, which merges into
    /// `window.cmuxBackdropState` and dispatches `cmux-backdrop`) and the page background rule.
    /// Install it at document start in every cmux-owned web view. The script's text is the core's
    /// (`theme.webScripts`, src/theme/web/scripts.rs), read once.
    public static let bootstrapScript: String = DesignCore.value("theme.webScripts", as: Scripts.self, else: Scripts()).bootstrapScript
}

nonisolated extension WebTheme {
    /// The page background (`--cmux-surface-background`) of a page made with these arguments, in the
    /// active scope: the surface's own background (`appearance.surfaces`) when it has one, else the
    /// surface token, opaque in an opaque window and clear over a material. A host asks it for what
    /// the page paints under its content (an agent page's saved picture, `PageImageBackground`).
    ///
    /// Swift-kept: the core's `theme.webPageBackground` takes every resolved input of the theme (the
    /// card and tooltip materials among them, the tooltip's alpha search); for this two-way pick a
    /// host reads per page that costs more than the pick. `theme.webTheme` makes the same choice for
    /// the variable (pinned by the core's `the_page_background_follows_the_window`).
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
        let request = ThemeRequest(tokens: WebTokens(tokens),
                                   resolved: WebResolved(tokens, reduceTransparency: reduceTransparency, surface: surfaceKind,
                                                         backgrounds: backgrounds, app: app),
                                   settings: WebSettings(scrollers: scrollers, glass: glass))
        let reply = DesignCore.value("theme.webTheme", request, as: ThemeReply.self, else: ThemeReply())
        self = reply.theme
        payloadJSON = reply.payloadJson
        applyScript = reply.applyScript
    }

    /// `family` first, then the system font for any character it lacks; empty for nil or blank. The
    /// family is a validated name (no `"`, `#`, `=` or control characters); a backslash is escaped,
    /// so the name stays one CSS string (`theme.webAppFontStack`).
    public static func appFontStack(_ family: String?) -> String {
        DesignCore.value("theme.webAppFontStack", FontRequest(family: family), else: "")
    }

    /// `data-cmux-font-smoothing` for `setting`: an explicit choice as it is; ``FontSmoothing/auto``
    /// the smoothing native text draws with now (`native`, ``ProcessFontSmoothing/chrome``), so text
    /// on a page and native text beside it draw the same pixels (the Liquid Glass Parity matrix:
    /// WebKit text on glass is exact only with the same smoothing on both sides). `theme.webPageSmoothing`.
    public static func pageSmoothing(_ setting: FontSmoothing, native: ProcessFontSmoothing) -> String {
        DesignCore.value("theme.webPageSmoothing",
                         SmoothingRequest(setting: setting.rawValue, nativeSmoothsStems: native.smoothsStems),
                         else: setting.rawValue)
    }

    /// `data-cmux-motion` for `policy`: `off` when the web category, the master switch or speed
    /// is off (the bootstrap stylesheet then ends every transition and animation at once),
    /// `reduced` under Reduce Motion, else `full` (`theme.webMotion`).
    public static func motionValue(_ policy: MotionPolicy) -> String {
        DesignCore.value("theme.webMotion",
                         MotionRequest(categoryAnimates: policy.categoryAnimates, reduceMotion: policy.reduceMotion),
                         else: "full")
    }

    /// The inputs of the page theme that no theme change pushes: `appearance.borders`, `appearance.fontSmoothing`, `appearance.appFont`,
    /// `appearance.liquidGlass`, `appearance.previousGlass`, the divider
    /// strength (`--cmux-chrome-divider`), the menu look (`appearance.menu.*`), the title area's tone and contrast and the chrome shade they
    /// make (`--cmux-sidebar-surface`, `--cmux-chrome-tone`, `--cmux-folder-fill`). The app repaints
    /// every page when one changes (`AppServices.observeBorders`).
    ///
    /// Swift-kept: only reads, printed as Swift prints them (`"\(design.menuLook)"`); the core's
    /// `theme.webPushInputs` takes the same printed values back, so a call moves no logic.
    @MainActor
    public static var pushInputs: [String] {
        let design = DesignSettings.shared
        return [Borders.current.mode.rawValue, design.fontSmoothing.rawValue, design.appFont ?? "", "\(design.liquidGlass)", "\(design.previousGlass)", "\(design.menuLook)", "\(ChromeTunables.dividerStrength.value)", design.effectiveTitleAreaTone.rawValue,
                "\(design.titleAreaContrast)", "\(Metrics.mainPaneChromeShade(isDark: false))", "\(Metrics.mainPaneChromeShade(isDark: true))"]
    }

    /// The glass secondary ink's share of the text as a color-mix percentage (``GlassMenuMaterial/webSecondaryInk(for:)``).
    static func glassInkSecondary(_ tokens: ThemeTokens) -> String {
        "\(Int((GlassMenuMaterial.webSecondaryInk(for: tokens) * 100).rounded()))%"
    }

    // MARK: - Color strings
    //
    // Swift-kept: the per-color formatters other types call in loops (TooltipSurface's 1% alpha
    // search runs `cssRounded` up to 100 times per theme, MenuLook and GlassBackdropPayload one per
    // color). A JSON hop per color costs more than the formatting. The core writes the theme's own
    // colors with the same functions (`theme.webCss`, src/theme/web/css.rs, pinned by
    // `hex_rounds_and_clamps` and `every_variable_comes_from_its_token`).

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

// MARK: - The core's request and reply (cmux-design-core src/theme/web/mod.rs)

private nonisolated struct ThemeRequest: Encodable {
    let tokens: WebTokens
    let resolved: WebResolved
    let settings: WebSettings
}

private nonisolated struct ThemeReply: Decodable {
    var theme = WebTheme()
    var payloadJson = "{}"
    var applyScript = ""
}

private nonisolated struct Scripts: Decodable {
    var bootstrapScript = ""
}

private nonisolated struct FontRequest: Encodable {
    let family: String?
}

private nonisolated struct SmoothingRequest: Encodable {
    let setting: String
    let nativeSmoothsStems: Bool
}

private nonisolated struct MotionRequest: Encodable {
    let categoryAnimates: Bool
    let reduceMotion: Bool
}

/// `ThemeRGB` as the core reads it (`{red, green, blue, alpha}`).
private nonisolated struct RGB: Encodable {
    let red, green, blue, alpha: Double

    init(_ color: ThemeRGB) {
        red = color.red
        green = color.green
        blue = color.blue
        alpha = color.alpha
    }
}

/// The `ThemeTokens` fields the web theme reads (`vars::WebTokens`).
private nonisolated struct WebTokens: Encodable {
    let isDark: Bool
    let windowBackground, surfaceBackground, elevatedBackground: RGB
    let textPrimary, textSecondary, textTertiary, separator: RGB
    let hoverFill, pressedFill, selectionFill, textSelection, caret: RGB
    let accent, onAccent, litGlyph, scrim, glassTint: RGB
    let ansi: [RGB]

    init(_ tokens: ThemeTokens) {
        isDark = tokens.isDark
        windowBackground = RGB(tokens.windowBackground)
        surfaceBackground = RGB(tokens.surfaceBackground)
        elevatedBackground = RGB(tokens.elevatedBackground)
        textPrimary = RGB(tokens.textPrimary)
        textSecondary = RGB(tokens.textSecondary)
        textTertiary = RGB(tokens.textTertiary)
        separator = RGB(tokens.separator)
        hoverFill = RGB(tokens.hoverFill)
        pressedFill = RGB(tokens.pressedFill)
        selectionFill = RGB(tokens.selectionFill)
        textSelection = RGB(tokens.textSelection)
        caret = RGB(tokens.caret)
        accent = RGB(tokens.accent)
        onAccent = RGB(tokens.onAccent)
        litGlyph = RGB(tokens.litGlyph)
        scrim = RGB(tokens.scrim)
        glassTint = RGB(tokens.glassTint)
        ansi = tokens.ansi.prefix(16).map(RGB.init)
    }
}

/// `appearance.surfaces.splitDivider` (`vars::DividerOverride`).
private nonisolated struct DividerOverride: Encodable {
    let color: RGB?
    let opacity: Double?
}

/// What the Swift types that still answer in Swift say for the variables (`vars::WebResolved`).
private nonisolated struct WebResolved: Encodable {
    let pageOpaque: Bool
    let hidesWhatIsBehind: Bool
    let windowTint: Double
    let surfaceFill: RGB?
    let surfaceOpaqueFill: RGB?
    let sidebarFill: RGB?
    let splitDivider: DividerOverride?
    let popupSurface: RGB
    let tooltipTint: RGB
    let tooltipInk: RGB
    let cardTint: RGB
    let cardRim: RGB
    let drawsLines: Bool
    let dividerStrength: Double
    let cornerFlushOn: Bool
    let chromeShade: Double
    let folderTabMinimumShade: Double
    let drawsInkFrame: Bool
    let buttonCornerRadius: Double
    let uiScale: Double
    let appVariables: [String: String]
    let sidebarCardVariables: [String: String]
    let sidebarRowVariables: [String: String]
    let menuLookVariables: [String: String]
    let wallpaperLightVariables: [String: String]

    @MainActor
    init(_ tokens: ThemeTokens, reduceTransparency: Bool, surface surfaceKind: SurfaceKind?,
         backgrounds: SurfaceBackgrounds, app: AppTheme?) {
        let backdrop = WindowBackdrop.current(tokens, reduceTransparency: reduceTransparency)
        let surface = tokens.surfaceBackground
        let tint = WindowBackdrop.currentTint(tokens)
        let lift = ChromeTunables.opaqueOverlayLift.value
        let card = CardMaterial(tokens, lift: lift, minimumOpacity: ChromeTunables.cardOpacity.value)
        let tooltip = TooltipSurface(tokens, lift: lift)
        let scale = DesignSettings.shared.uiScale
        pageOpaque = backdrop.panesPaintBackground
        hidesWhatIsBehind = backdrop.hidesWhatIsBehind
        windowTint = tint
        surfaceFill = surfaceKind.flatMap { backgrounds.fill(for: $0, tokens: tokens, windowTint: tint) }.map(RGB.init)
        surfaceOpaqueFill = surfaceKind.map {
            RGB(backgrounds.opaqueFill(for: $0, tokens: tokens, base: surface.withAlpha(1), windowTint: tint))
        }
        sidebarFill = backgrounds.fill(for: .sidebar, tokens: tokens, windowTint: tint).map(RGB.init)
        splitDivider = backgrounds.overrides[.splitDivider].map { DividerOverride(color: $0.color.map(RGB.init), opacity: $0.opacity) }
        popupSurface = RGB(tokens.opaqueOverlayFill(lift: lift))
        tooltipTint = RGB(tooltip.tint)
        tooltipInk = RGB(tooltip.ink)
        cardTint = RGB(card.tint)
        cardRim = RGB(card.rim)
        drawsLines = Borders.drawsLines
        dividerStrength = Double(ChromeTunables.dividerStrength.value)
        cornerFlushOn = CornerFlush.current.isOn
        chromeShade = Double(Metrics.mainPaneChromeShade(isDark: tokens.isDark, tokens: tokens))
        folderTabMinimumShade = Double(Metrics.folderTabMinimumShade)
        drawsInkFrame = Metrics.drawsInkFrame
        buttonCornerRadius = Double(Metrics.buttonCornerRadius)
        uiScale = Double(scale)
        // Swift-kept: `--cmux-glass-ink-secondary` (#66644) is newer than the pinned core's variable set, so it
        // rides in with the app's variables, which the core merges under its own names.
        appVariables = (app ?? ThemeScope.app.store.appTheme ?? tokens.app).cssVariables
            .merging(["--cmux-glass-ink-secondary": WebTheme.glassInkSecondary(tokens)]) { own, _ in own }
        sidebarCardVariables = SidebarRowTokens.current.card.cssVariables(pageZoom: scale)
        sidebarRowVariables = SidebarRowTokens.current.rowCSSVariables(pageZoom: scale)
        menuLookVariables = DesignSettings.shared.menuLook.webVariables
        wallpaperLightVariables = BackdropImageStore.shared.light.cssVariables
    }
}

/// The settings the theme reads besides the variables' (`payload::WebSettings`).
private nonisolated struct WebSettings: Encodable {
    struct Transition: Encodable {
        let duration, easing, space: String
    }

    let scrollers: String
    let transition: Transition
    let terminalFontFamily: String?
    let terminalFallbackFamilies: [String]
    let indicatorsAnimateLoops: Bool
    let statusIndicatorStatic: Bool
    let workingLook: String
    let webAnimates: Bool
    let reduceMotion: Bool
    let liquidGlass: Bool
    let glassMode: String
    let previousGlass: Bool
    let decorations: [String: String]
    let slots: [String: String]
    let fontSmoothing: String
    let nativeSmoothsStems: Bool
    let wallpaperLight: Bool
    let experiments: [String: Bool]
    let appFont: String?

    @MainActor
    init(scrollers: String?, glass: GlassLensMode?) {
        let design = DesignSettings.shared
        let colors = ColorTransition.current
        let web = Motion.web.policy
        self.scrollers = scrollers ?? SystemScrollers.pageValue
        transition = Transition(duration: colors.cssDuration, easing: colors.cssEasing, space: colors.space.rawValue)
        terminalFontFamily = design.effectiveTerminalFontFamily
        terminalFallbackFamilies = design.terminalConfigFontFamilies
        indicatorsAnimateLoops = Motion.indicators.animatesLoops
        statusIndicatorStatic = design.statusIndicator.animation == .static
        workingLook = StatusWorkingLook.tunable.value.rawValue
        webAnimates = web.categoryAnimates
        reduceMotion = web.reduceMotion
        liquidGlass = design.liquidGlass
        // The lens mode is read only while Liquid Glass is on, as before (off sends `off`).
        glassMode = design.liquidGlass ? (glass ?? .current).rawValue : GlassLensMode.lens.rawValue
        previousGlass = design.previousGlass
        decorations = ThemeDecorations.current.payload
        slots = design.themeSlots
        fontSmoothing = design.fontSmoothing.rawValue
        nativeSmoothsStems = ProcessFontSmoothing.chrome.smoothsStems
        wallpaperLight = BackdropImageStore.shared.light.pageStyle != nil
        experiments = design.experiments
        appFont = design.appFont
    }
}
