public import CmuxTheme
public import CmuxNextDesignTokens

/// The address bar's fills, from the terminal theme (cx-d0d.101): the bar
/// is a tonal step of the theme's text color over the toolbar, stronger on
/// hover. While editing, and as the top of the suggestion card, it is the
/// opaque `card` color, as the card is: the background (light) or a 0.12
/// step toward the text (dark), the reference's results surface (chief
/// 2026-10-15: the omnibar matches it; other overlays keep the popup surface).
///
/// Steps are fractions from the background toward the text, read off 2x
/// captures of the reference browser's default theme (light and dark,
/// idle, hover, focused, suggestions; the table is in the bead). Over an
/// opaque toolbar of the background color each fill composites to exactly
/// `background.mixed(toward: text, step)`.
///
/// See-through windows (`background-opacity` below 1, a background image,
/// glass): the bar keeps the window's transparency. Its fill is the
/// background at `coverage` with the text-color step over it, so the
/// toolbar and the bar stay one material and the bar only shifts the tone.
/// `coverage` is the user's `browser.omnibar.backgroundOpacity`, raised to
/// the least value at which the primary text keeps 4.5:1 over the bar laid
/// on pure black and on pure white (the worst a desktop can be behind the
/// window), so the text reads over anything without a muddy slab. With a
/// toolbar color of its own (`appearance.surfaces.browserChrome`) the bar
/// is the same step over the theme background at `coverage`.
public nonisolated struct AddressBarSurface: Hashable, Sendable {
    public enum State: String, Sendable, CaseIterable {
        case rest, hover
    }

    public let background: ThemeRGB
    public let text: ThemeRGB
    public let isDark: Bool
    /// The window's own tint opacity behind the toolbar (1: opaque window).
    public let windowOpacity: Double

    public init(_ tokens: ThemeTokens, windowOpacity: Double) {
        background = tokens.surfaceBackground.withAlpha(1)
        text = tokens.textPrimary.withAlpha(1)
        isDark = tokens.isDark
        self.windowOpacity = min(max(windowOpacity, 0), 1)
    }

    /// The bar's fill in `state` at the user's `coverage` (0...1).
    @MainActor public func fill(_ state: State, coverage: Double) -> ThemeRGB {
        let reply = resolved(coverage)
        return (state == .rest ? reply.restFill : reply.hoverFill).rgb
    }

    /// The opaque suggestion card, and the bar while editing or topping it.
    @MainActor public var card: ThemeRGB { resolved(0).card.rgb }

    /// A selected suggestion row over `card`, when the theme's selection is neutral.
    @MainActor public var rowSelected: ThemeRGB { resolved(0).rowSelected.rgb }

    /// `coverage` raised to the legibility floor of every state (rest and
    /// hover); any value in an opaque window.
    @MainActor public func resolvedCoverage(_ coverage: Double) -> Double { resolved(coverage).resolvedCoverage }

    // MARK: - The wire of `tokens.omnibar_ink_surface` (cmux-design-core `tokens/omnibar_ink.rs`)

    /// This surface on the wire (`SurfaceWire`).
    var wire: SurfaceWire {
        // JSON has no NaN. A NaN opacity (kept as is above, as before) failed both `windowOpacity < 1` tests, so it
        // reads as opaque; its toolbar grounds stay in Swift (``toolbarGrounds``).
        SurfaceWire(background: OmnibarInk.Wire(background), text: OmnibarInk.Wire(text), isDark: isDark,
                    windowOpacity: windowOpacity.isNaN ? 1 : windowOpacity)
    }

    nonisolated struct SurfaceWire: Encodable, Hashable, Sendable {
        let background: OmnibarInk.Wire
        let text: OmnibarInk.Wire
        let isDark: Bool
        let windowOpacity: Double
    }

    private nonisolated struct SurfaceRequest: Encodable {
        let surface: SurfaceWire
        let coverage: Double
    }

    nonisolated struct SurfaceReply: Decodable, Sendable {
        let resolvedCoverage: Double
        let restFill: OmnibarInk.Wire
        let hoverFill: OmnibarInk.Wire
        let card: OmnibarInk.Wire
        let rowSelected: OmnibarInk.Wire
        let desktops: [OmnibarInk.Wire]
        let toolbarGrounds: [OmnibarInk.Wire]

        /// The neutral reply (a pin without the op, Release only): the bare background, the coverage as asked.
        init(plain s: AddressBarSurface, coverage: Double) {
            let ground = OmnibarInk.Wire(s.background)
            resolvedCoverage = min(max(coverage, 0), 1)
            (restFill, hoverFill, card) = (ground, ground, ground)
            rowSelected = OmnibarInk.Wire(s.text.withAlpha(0))
            (desktops, toolbarGrounds) = ([ground], [ground])
        }
    }

    /// Every derived value of this surface at `coverage`, decided in Rust once per theme, window and coverage.
    @MainActor func resolved(_ coverage: Double) -> SurfaceReply {
        let coverage = coverage.isFinite ? coverage : 0
        return OmnibarInk.memo.value("tokens.omnibar_ink_surface", SurfaceRequest(surface: wire, coverage: coverage),
                                     as: SurfaceReply.self, else: SurfaceReply(plain: self, coverage: coverage))
    }
}

public extension Palette {
    /// The address bar surface of the active theme scope and its window.
    @MainActor static var addressBar: AddressBarSurface {
        let tokens = ThemeContext.active ?? ThemeScope.app.tokens
        let backdrop = WindowBackdrop.current(tokens, reduceTransparency: ReduceTransparency.shared.isEnabled)
        return AddressBarSurface(tokens, windowOpacity: backdrop.tintOpacity)
    }

    /// Whether the theme's selection is an accent color (`appearance.accent`), not the neutral one.
    @MainActor static var selectionIsAccent: Bool {
        let tokens = ThemeContext.active ?? ThemeScope.app.tokens
        return tokens.accent != tokens.textPrimary
    }
}
