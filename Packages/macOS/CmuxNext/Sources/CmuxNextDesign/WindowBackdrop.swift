import Foundation
public import CoreGraphics
public import CmuxNextDesignTokens

/// How the window behind the terminal is drawn for the resolved
/// `background-opacity` and `background-blur`: one ``WindowMaterial`` for
/// the whole window with one theme tint over it (only the tint for
/// ``WindowMaterial/translucent``).
///
/// The window is non-opaque for every material other than
/// ``WindowMaterial/opaque``, with a white background at alpha 0.001 (not
/// clear, so it keeps its shadow and hit
/// testing). A frosted window takes its blur as the window's CGS radius
/// (``windowBlurRadius``, 0 for every other material), so only Liquid
/// Glass hosts a material view, which blurs by itself.
///
/// ```swift
/// let backdrop = WindowBackdrop(themeTokens, reduceTransparency: false)
/// window.setBackgroundBlurRadius(backdrop.windowBlurRadius)
/// ```
public nonisolated struct WindowBackdrop: Equatable, Sendable {
    /// The one material behind the window's content.
    public var material: WindowMaterial
    /// Alpha of the theme tint over the material (glass carries it as its
    /// own tint): the resolved
    /// `background-opacity`, or 1 for an opaque window.
    public var tintOpacity: Double
    /// Optional bundled art beneath the material; hidden in opaque mode.
    public var art: BackdropArt? = nil
    /// Optional bundled or system image beneath the material.
    public var selection: BackdropSelection? = nil
    /// How far the art itself is blurred (Gaussian radius in points): Frosted's radius over art,
    /// 0 otherwise. The window's own frost blurs only the desktop behind it, which opaque art
    /// hides, so over art the material blurs the picture instead.
    public var artBlurRadius: Int = 0
    /// The card lift the automatic veil chose for this picture and theme (``PictureLegibility/Veil``); nil when the
    /// veil is fixed (a dark theme, a picture not read yet, an Opacity of the person's own).
    public var automaticCardLift: Double? = nil
    /// The art's own opacity: 1, or ``windowGlassArtOpacity`` under Window Glass (the Clear Glass
    /// material over art, cx-t2x.6), so the desktop and the windows behind read through it a little.
    public var artOpacity: Double = 1
    /// How much of the art covers what is behind a Window Glass window: most of it, so the art leads
    /// and the desktop shows only a little. At 0.55 the desktop was nearly half the picture (Leo,
    /// 2026-11-07: "the point is to have the art show through and be shown nicely / the desktop ehhh i
    /// guess a little / but former is the biggest one").
    public static let windowGlassArtOpacity = 0.85
    /// Live experimental adjustments applied to the tint.
    public var tuning: AppearanceTuning = .identity
    /// The one-time texture pass applied when artwork is loaded.
    public var texture: BackdropTexture = .default
    /// Alpha of the white window background while non-opaque.
    public let windowBackgroundAlpha: CGFloat = 0.001

    /// Whether the window is opaque (no material).
    public var isOpaque: Bool { material == .opaque }
    /// Whether a picture covers what is behind the window: see-through to the picture and its veil,
    /// and at most a little of the desktop (Window Glass draws its art at
    /// ``windowGlassArtOpacity``, so the art leads). A reading page can then be clear
    /// (`--cmux-reading-background`), as the terminals over the same picture are (user 2026-11-19:
    /// under Window Glass "markdown viewer bg is not transparent anymore").
    public var hidesWhatIsBehind: Bool { selection != nil && !isOpaque && artOpacity >= Self.windowGlassArtOpacity }
    /// Panes (and the views behind a surface) paint the background only in
    /// an opaque window. Over a material the root's tint is the one
    /// translucent sheet and every layer above it stays clear, so the
    /// terminal shows the background at the configured opacity once.
    public var panesPaintBackground: Bool { isOpaque }
    /// The fill of a card on this window (Settings groups): ``ThemeTokens/cardFill``, a faint tint,
    /// except over a picture in a light theme, where the card lifts by the theme background at
    /// ``lightCardLift`` so it separates from the art under it. A light tint lets the picture's
    /// colors through as mid tones, and a 3.5% film left the cards barely apart from it (Leo,
    /// 2026-12-11: "the tinting on the background is a bit uncomfy and too intense"). Dark keeps its own.
    public func cardFill(_ tokens: ThemeTokens) -> ThemeRGB {
        let lift = cardLift(tokens)
        return lift > 0 ? tokens.surfaceBackground.withAlpha(lift) : tokens.cardFill
    }

    /// How much of the theme background a card lays under its content on this window: over a picture in a light
    /// theme, the least lift from ``lightCardLift`` up that keeps the theme's own secondary and tertiary text at
    /// WCAG contrast over the darkest pixel a picture can have (``lightCardLift(_:tint:)``), else 0 (the card
    /// keeps its faint film). Pages read it as `--cmux-picture-card-lift` (``WebTheme``), so the Settings page's
    /// cards lift with the native ones.
    public func cardLift(_ tokens: ThemeTokens) -> Double {
        guard selection != nil, !isOpaque, !tokens.isDark else { return 0 }
        switch UserDefaults.standard.string(forKey: "variantVeilMode") ?? "auto" {
        case "before": return 0
        case "80104": return Self.lightCardLift
        default: return automaticCardLift ?? Self.lightCardLift(tokens, tint: tintOpacity)
        }
    }

    /// The lift a light theme's card needs over a picture under a tint of alpha `tint`: the least in
    /// ``lightCardLift``...``lightCardLiftCeiling`` at which secondary text holds ``cardSecondaryContrast`` and
    /// tertiary ``cardTertiaryContrast`` on the card over a black pixel. Per theme, from its own surface and inks: a
    /// low-contrast theme (Solarized Light, Catppuccin Latte) lifts more than a high-contrast one, and none lifts
    /// less than the 0.6 every light theme had (Leo, 2026-12-11: "but i think you guys should be testing it with
    /// other themes too"; a sweep of the 134 shipped light themes over five pictures found 110 below 4.5:1 at 0.6).
    public static func lightCardLift(_ tokens: ThemeTokens, tint: Double) -> Double {
        let surface = tokens.surfaceBackground
        let tint = min(max(tint, 0), 1)
        func holds(_ lift: Double) -> Bool {
            // Over black the window is `surface` at `tint`; the card lays `surface` at `lift` over that.
            let k = lift + (1 - lift) * tint
            let ground = ThemeRGB(red: surface.red * k, green: surface.green * k, blue: surface.blue * k)
            return tokens.textSecondary.contrast(with: ground) >= cardSecondaryContrast
                && tokens.textTertiary.contrast(with: ground) >= cardTertiaryContrast
        }
        if holds(lightCardLift) { return lightCardLift }
        var low = lightCardLift, high = lightCardLiftCeiling
        for _ in 0..<24 {
            let mid = (low + high) / 2
            if holds(mid) { high = mid } else { low = mid }
        }
        return high
    }

    /// The most a light theme's card lifts over a picture (``lightCardLift(_:tint:)``): some of the picture still
    /// reads through the card.
    public static let lightCardLiftCeiling = 0.92
    /// Secondary text on a light card over a picture: WCAG AA (4.5:1) and a margin for the card's ink film.
    public static let cardSecondaryContrast = 4.7
    /// Tertiary text on a light card over a picture: 3:1 and the same margin.
    public static let cardTertiaryContrast = 3.2

    /// The least a light theme's card lifts over a picture (``lightCardLift(_:tint:)``): Claude Light's, where 9.6%
    /// of the picture still reads through the card.
    public static let lightCardLift = 0.6

    /// The behind-window blur radius the window takes for this backdrop
    /// (``NSWindow/setBackgroundBlurRadius(_:)``): frosted's own `background-blur` radius, and
    /// 0 for every other material, which clears an earlier frost (glass
    /// blurs in its own view; see-through and opaque have none).
    public let windowBlurRadius: Int
    /// The frost radius Ghostty.app uses for the glass styles where Liquid
    /// Glass is missing.
    public static let glassFallbackBlurRadius = 20
    /// The most a tint over art covers it (window, workspace or pane Opacity): at 1 the window
    /// turns opaque and hides the art, so Opacity reaches 100% everywhere (2026-10-21).
    public static let maximumWorkspaceTint = 1.0

    /// The backdrop for one resolved opacity and blur.
    ///
    /// - Parameter backgroundOpacity: `background-opacity`, 0...1.
    /// - Parameter backgroundBlur: `background-blur` in Ghostty's C
    ///   encoding: 0 off, > 0 radius, -1 `macos-glass-regular`, -2
    ///   `macos-glass-clear`.
    /// - Parameter reduceTransparency: The user's Reduce Transparency
    ///   setting; on, the window is opaque whatever the config says.
    /// - Parameter liquidGlass: Whether this Mac draws Liquid Glass. Without
    ///   it (before macOS 26) the glass styles frost the window at
    ///   ``glassFallbackBlurRadius``, as Ghostty.app does.
    public init(backgroundOpacity: Double, backgroundBlur: Int, reduceTransparency: Bool = false,
                liquidGlass: Bool = Glass.isLiquidGlassAvailable) {
        let opacity = min(max(backgroundOpacity, 0), 1)
        let backgroundBlur = backgroundBlur < 0 && !liquidGlass ? Self.glassFallbackBlurRadius : backgroundBlur
        let material: WindowMaterial
        if reduceTransparency {
            material = .opaque
        } else if backgroundBlur == -2 {
            material = .glass(.clear)
        } else if backgroundBlur < 0 {
            material = .glass(.regular)
        } else if opacity < 1 {
            material = backgroundBlur > 0 ? .frosted : .translucent
        } else {
            material = .opaque
        }
        self.material = material
        tintOpacity = material == .opaque ? 1 : opacity
        windowBlurRadius = material == .frosted ? backgroundBlur : 0
    }

    /// The window the tokens' resolved opacity and blur describe: the one
    /// place chrome, panes and the window root read painting from.
    ///
    /// Over a picture, readability comes from the window's own controls, applied the same way
    /// whatever the picture is (Leo, 2026-10-20): the tint is the Opacity asked for, the material
    /// blurs (Frosted blurs the picture, glass refracts it). No picture raises the tint to a
    /// legibility floor and no work brings a tint of its own.
    ///
    /// - Parameter tokens: The theme tokens of the view's scope.
    /// - Parameter reduceTransparency: The user's Reduce Transparency setting.
    /// - Parameter art: Bundled art below the window's material and tint.
    /// - Parameter tintOpacity: The tint over art the user chose (`ThemeScope.backdropTintOpacity`:
    ///   a workspace's own, else the window Opacity); at most ``maximumWorkspaceTint``. Unset,
    ///   over art the theme's own ``ThemeTokens/wallpaperTintOpacity``.
    /// - Parameter legibility: The picture's legibility (``ThemeScope/backdropLegibility``): a light theme's wash and
    ///   card lift then follow the picture (``PictureLegibility/veil(_:)``) unless the person set an Opacity.
    public init(_ tokens: ThemeTokens, reduceTransparency: Bool = false, art: BackdropArt? = nil,
                selection: BackdropSelection? = nil, tuning: AppearanceTuning = .identity,
                texture: BackdropTexture = .default, tintOpacity workspaceTint: Double? = nil,
                legibility: PictureLegibility? = nil) {
        let resolvedSelection = selection ?? art.map(BackdropSelection.art)
        // A light theme over a picture whose stats are read, with no Opacity of the person's own: the automatic veil
        // (``PictureLegibility``), the lightest wash that keeps the theme's text readable over this picture.
        // DO NOT MERGE: gallery knob. variantVeilMode: before (0.56 floor, film cards), 80104 (fixed wash, 0.6 lift), auto.
        let variantMode = UserDefaults.standard.string(forKey: "variantVeilMode") ?? "auto"
        let automatic = resolvedSelection != nil && workspaceTint == nil && tokens.backgroundOpacity >= 1 && variantMode == "auto"
            ? legibility?.veil(tokens) : nil
        let fixedWash: Double = {
            guard variantMode == "before", !tokens.isDark else { return tokens.wallpaperTintOpacity }
            let headroom = min(max((tokens.textPrimary.contrast(with: tokens.windowBackground) - 4.5) / 8, 0), 1)
            let bias = min(max((tokens.windowBackground.relativeLuminance - 0.18) * 0.12, -0.03), 0.08)
            return min(max(0.56 + (1 - headroom) * 0.10 + bias, 0.52), 0.76)
        }()
        let opacity = if resolvedSelection != nil, let workspaceTint {
            min(max(workspaceTint, 0), Self.maximumWorkspaceTint)
        } else if resolvedSelection == nil || tokens.backgroundOpacity < 1 {
            tokens.backgroundOpacity
        } else {
            automatic?.wash ?? fixedWash
        }
        self.init(backgroundOpacity: opacity, backgroundBlur: tokens.backgroundBlur,
                  reduceTransparency: reduceTransparency)
        // Window Glass: the Clear Glass setting (`background-blur` -2, frosted where Liquid Glass
        // is missing) over art; the desktop and the windows behind read through the art.
        let windowGlass = resolvedSelection != nil && !isOpaque && tokens.backgroundBlur == -2
        if windowGlass { artOpacity = Self.windowGlassArtOpacity }
        if resolvedSelection != nil, material == .frosted { artBlurRadius = windowBlurRadius }
        self.art = art
        self.selection = resolvedSelection
        automaticCardLift = automatic?.cardLift
        self.tuning = tuning
        self.texture = texture
    }
}
