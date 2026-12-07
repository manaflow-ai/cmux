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
    /// Over a picture two controls decide it, apart (Lawrence, 2026-12-06: "separate settings for
    /// window transparency vs background image/video transparency"): how much of the theme color
    /// veils the picture (`tintOpacity`: a workspace's own, else `1 - appearance.pictureOpacity`,
    /// else the theme's legible ``ThemeTokens/wallpaperTintOpacity``), and how much of the desktop
    /// the window hides (`windowOpacity`, `appearance.backgroundOpacity`). Unset, the picture
    /// covers the desktop as it always did (Window Glass lets ``windowGlassArtOpacity`` through).
    /// The material blurs (Frosted blurs the picture, glass refracts it); no picture raises the
    /// tint to a legibility floor.
    ///
    /// - Parameter tokens: The theme tokens of the view's scope.
    /// - Parameter reduceTransparency: The user's Reduce Transparency setting; on, the window is
    ///   opaque and shows no picture, whatever the two opacities say.
    /// - Parameter art: Bundled art below the window's material and tint.
    /// - Parameter tintOpacity: The veil over a picture (`ThemeScope.backdropTintOpacity`: a
    ///   workspace's own, else `1 - appearance.pictureOpacity`); at most ``maximumWorkspaceTint``.
    ///   Unset, over art the theme's own ``ThemeTokens/wallpaperTintOpacity`` (or, while
    ///   `windowOpacity` is unset too, a translucent Ghostty config's `background-opacity`).
    /// - Parameter windowOpacity: The window's opacity over a picture (`ThemeScope.backdropWindowOpacity`,
    ///   `appearance.backgroundOpacity`); nil keeps the picture covering what is behind.
    public init(_ tokens: ThemeTokens, reduceTransparency: Bool = false, art: BackdropArt? = nil,
                selection: BackdropSelection? = nil, tuning: AppearanceTuning = .identity,
                texture: BackdropTexture = .default, tintOpacity workspaceTint: Double? = nil,
                windowOpacity: Double? = nil) {
        let resolvedSelection = selection ?? art.map(BackdropSelection.art)
        let windowOpacity = resolvedSelection == nil ? nil : windowOpacity.map { min(max($0, 0), 1) }
        let veil = if resolvedSelection != nil, let workspaceTint {
            min(max(workspaceTint, 0), Self.maximumWorkspaceTint)
        } else if resolvedSelection == nil || (windowOpacity == nil && tokens.backgroundOpacity < 1) {
            tokens.backgroundOpacity
        } else {
            tokens.wallpaperTintOpacity
        }
        let split = windowOpacity.map { Self.layers(windowOpacity: $0, veil: veil) }
        self.init(backgroundOpacity: split?.tint ?? veil, backgroundBlur: tokens.backgroundBlur,
                  reduceTransparency: reduceTransparency)
        if let split {
            artOpacity = split.art
        } else if resolvedSelection != nil, !isOpaque, tokens.backgroundBlur == -2 {
            // Window Glass: the Clear Glass setting (`background-blur` -2, frosted where Liquid
            // Glass is missing) over art; the desktop and the windows behind read through the art.
            artOpacity = Self.windowGlassArtOpacity
        }
        if resolvedSelection != nil, material == .frosted { artBlurRadius = windowBlurRadius }
        self.art = art
        self.selection = resolvedSelection
        self.tuning = tuning
        self.texture = texture
    }

    /// The art's opacity and the tint over it that show a picture veiled by `veil` (the theme
    /// color's share over the picture) in a window `windowOpacity` opaque: the window hides
    /// `windowOpacity` of the desktop, and of what it shows, `veil` is the theme color.
    ///
    /// The art lies under the tint, so the desktop shows through both: `(1 - tint)(1 - art)`
    /// is `1 - windowOpacity`, and the picture's share `(1 - tint) art` is
    /// `windowOpacity (1 - veil)`.
    ///
    /// ```swift
    /// WindowBackdrop.layers(windowOpacity: 1, veil: 0.6)   // (art: 1, tint: 0.6): today's look
    /// WindowBackdrop.layers(windowOpacity: 0.5, veil: 0.6) // (art: 0.29, tint: 0.3): half the desktop shows
    /// ```
    public static func layers(windowOpacity: Double, veil: Double) -> (art: Double, tint: Double) {
        let window = min(max(windowOpacity, 0), 1), veil = min(max(veil, 0), 1)
        // A window that hides the desktop: the picture fully, under the veil as it always was.
        guard window < 1 else { return (1, veil) }
        let tint = window * veil
        let shown = 1 - tint
        // Nothing of the picture or the desktop shows (an opaque window all theme color): the art
        // is hidden under the opaque tint anyway.
        guard shown > 0 else { return (1, 1) }
        return (min(max(window * (1 - veil) / shown, 0), 1), tint)
    }

    /// How much of what is behind the window it hides: the art and the tint over it together.
    public var windowOpacity: Double {
        if isOpaque { return 1 }
        let art = selection == nil ? 0 : artOpacity
        return 1 - (1 - tintOpacity) * (1 - art)
    }

    /// How strongly the picture shows of what the window shows (1 minus the theme color's share
    /// over it); nil without a picture.
    public var pictureOpacity: Double? {
        guard selection != nil else { return nil }
        if isOpaque { return 0 }
        let hidden = windowOpacity
        guard hidden > 0 else { return 1 - tintOpacity }
        return min(max((1 - tintOpacity) * artOpacity / hidden, 0), 1)
    }
}
