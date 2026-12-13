public import AppKit
public import CmuxTheme
public import CmuxNextDesignTokens

/// The omnibar's ink (https://github.com/manaflow-ai/cmux/issues/50986): one set of text and icon colors
/// for everything drawn on the bar (the URL's host and path, the typed text, the placeholder and caret, the
/// site-info chip, the bookmark star in both states, the profile and machine badges), fitted to every
/// ground the bar can show: its rest and hover fill, its glass, a see-through window over a black or a white
/// desktop, and the opaque card while editing. Each ink keeps the theme's own color when it reads at
/// ``ThemeTokens/minimumTextContrast`` on all of them, and moves toward black or white until it does
/// otherwise.
///
/// Before, each element took a fixed theme tone (`textPrimary`, `textSecondary`, the primary at 83%) with no
/// look at the bar it sat on: the secondary tone, muted to 4.5:1 over the bare window, fell under it over the
/// bar's lift, the glass or a see-through window, and the star drew the secondary tone until it was clicked
/// and the primary after (a hollow gray star turning white). One ink per bar, not per state: hover, focus
/// and bookmarking change no element's color.
public nonisolated struct OmnibarInk: Hashable, Sendable {
    /// The host, typed text, plain text, "Not secure" label and caret.
    public let primary: ThemeRGB
    /// The path after the host and the placeholder.
    public let secondary: ThemeRGB
    /// The site-info glyph, the star (hollow and filled alike) and the badges' text and glyphs.
    public let icon: ThemeRGB
    /// The opaque grounds the inks were fitted to.
    public let grounds: [ThemeRGB]

    /// Inks for `grounds` (each composited to opaque), from the theme's `text` and `secondaryText`.
    /// The icon starts from Chrome's results-icon tone, the primary at 83%. Rust decides
    /// (`tokens.omnibar_ink_new`, cmux-design-core `tokens/omnibar_ink.rs`), once per distinct input.
    @MainActor public init(text: ThemeRGB, secondaryText: ThemeRGB, grounds: [ThemeRGB],
                           minimum: Double = ThemeTokens.minimumTextContrast) {
        self.init(Self.memo.value("tokens.omnibar_ink_new", NewRequest(text: Wire(text), secondaryText: Wire(secondaryText),
                                                                        grounds: grounds.map(Wire.init), minimum: minimum),
                                  as: InkWire.self,
                                  else: InkWire(primary: text, secondary: secondaryText, icon: text, grounds: grounds)))
    }

    init(_ wire: InkWire) {
        primary = wire.primary.rgb
        secondary = wire.secondary.rgb
        icon = wire.icon.rgb
        grounds = wire.grounds.map(\.rgb)
    }

    /// The replies of `tokens.omnibar_ink_*`, held by ``DesignSettings/shared`` (`TokenMemos`).
    @MainActor static var memo: DesignCore.Cache { DesignSettings.shared.tokenMemos.designCore }

    /// The icon ink for a mark that sits on the bar bare and on each of `plates` laid over it (a badge's plate, the
    /// star's and the chip's hover and press plates): the icon ink when it reads on all of them, else the primary, else a
    /// step toward black or white. One color, so a hover or a press changes the plate, never the mark.
    @MainActor public func icon(on plates: [ThemeRGB], bare: Bool = true, minimum: Double = ThemeTokens.minimumTextContrast) -> ThemeRGB {
        Self.memo.value("tokens.omnibar_ink_icon_on", IconOnRequest(ink: InkWire(self), plates: plates.map(Wire.init),
                                                                    bare: bare, minimum: minimum),
                        as: Wire.self, else: Wire(icon)).rgb
    }

    /// The least contrast `ink` keeps over `grounds` (composited, for a translucent ink).
    @MainActor public static func worstContrast(_ ink: ThemeRGB, over grounds: [ThemeRGB]) -> Double {
        memo.value("tokens.omnibar_ink_worst_contrast", WorstRequest(ink: Wire(ink), grounds: grounds.map(Wire.init)),
                   as: Double.self, else: 1)
    }
}

// MARK: - The wire of `tokens.omnibar_ink_*` (cmux-design-core `tokens/omnibar_ink.rs`, `tokens/color.rs`)

extension OmnibarInk {
    /// A colour on the wire: sRGB 0...1 and opacity.
    nonisolated struct Wire: Codable, Hashable, Sendable {
        let r: Double, g: Double, b: Double, a: Double
        init(_ c: ThemeRGB) { (r, g, b, a) = (c.red, c.green, c.blue, c.alpha) }
        var rgb: ThemeRGB { ThemeRGB(red: r, green: g, blue: b, alpha: a) }
    }

    nonisolated struct InkWire: Codable, Hashable, Sendable {
        let primary: Wire, secondary: Wire, icon: Wire
        let grounds: [Wire]
        init(_ ink: OmnibarInk) {
            self.init(primary: ink.primary, secondary: ink.secondary, icon: ink.icon, grounds: ink.grounds)
        }
        init(primary: ThemeRGB, secondary: ThemeRGB, icon: ThemeRGB, grounds: [ThemeRGB]) {
            (self.primary, self.secondary, self.icon) = (Wire(primary), Wire(secondary), Wire(icon))
            self.grounds = grounds.map(Wire.init)
        }
    }

    private nonisolated struct NewRequest: Encodable {
        let text: Wire, secondaryText: Wire
        let grounds: [Wire]
        let minimum: Double
    }

    private nonisolated struct IconOnRequest: Encodable {
        let ink: InkWire
        let plates: [Wire]
        let bare: Bool
        let minimum: Double
    }

    private nonisolated struct WorstRequest: Encodable {
        let ink: Wire
        let grounds: [Wire]
    }

    nonisolated struct ReadsRequest: Encodable {
        let grounds: [Wire]
        let color: Wire
    }
}

public extension AddressBarSurface {
    /// What draws under the bar's ink at rest (`OmnibarGlassLook.Material`).
    nonisolated enum Backing: Hashable, Sendable {
        /// The flat tonal fill at the look's `coverage`.
        case flat(coverage: Double)
        /// No fill: the toolbar shows through; `hover` is the see-through hover fill.
        case clear(hover: ThemeRGB)
        /// Glass: the material in this theme's light or dark look, under each of `tints` (the rest tint and the
        /// editing one, stronger; nil: none) and the bar's `hover` lift.
        case glass(tints: [ThemeRGB?], hover: ThemeRGB)
    }

    /// The desktop extremes behind a see-through window (`worstContrast`); one ground in an opaque window.
    @MainActor var desktops: [ThemeRGB] { resolved(0).desktops.map(\.rgb) }

    /// The toolbar behind the bar over each desktop: the theme background at the window's opacity.
    @MainActor var toolbarGrounds: [ThemeRGB] {
        // A NaN opacity composites in Swift, as before: Rust takes no NaN.
        guard !windowOpacity.isNaN else { return desktops.map { background.withAlpha(windowOpacity).composited(over: $0) } }
        return resolved(0).toolbarGrounds.map(\.rgb)
    }

    /// Every opaque ground the bar can show its ink on with `backing`: rest and hover, over each desktop,
    /// and the opaque card the bar becomes while editing (`tokens.omnibar_ink_grounds`).
    @MainActor func inkGrounds(_ backing: Backing) -> [ThemeRGB] {
        OmnibarInk.memo.value("tokens.omnibar_ink_grounds", GroundsRequest(surface: wire, backing: backing),
                              as: [OmnibarInk.Wire].self, else: [OmnibarInk.Wire(background)]).map(\.rgb)
    }

    /// The bar's ink with `backing` (`tokens.omnibar_ink_for_surface`).
    @MainActor func ink(_ backing: Backing, secondaryText: ThemeRGB) -> OmnibarInk {
        OmnibarInk(OmnibarInk.memo.value("tokens.omnibar_ink_for_surface",
                                         ForSurfaceRequest(surface: wire, backing: backing, secondaryText: OmnibarInk.Wire(secondaryText)),
                                         as: OmnibarInk.InkWire.self,
                                         else: OmnibarInk.InkWire(primary: text, secondary: secondaryText, icon: text, grounds: [background])))
    }
}

/// `Backing` on the wire: `{"kind": "flat" | "clear" | "glass", ...}` (`BackingWire`).
nonisolated extension AddressBarSurface.Backing: Codable {
    private nonisolated enum Key: String, CodingKey { case kind, coverage, hover, tints }

    public nonisolated init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "flat": self = .flat(coverage: try c.decode(Double.self, forKey: .coverage))
        case "clear": self = .clear(hover: try c.decode(OmnibarInk.Wire.self, forKey: .hover).rgb)
        case "glass": self = .glass(tints: try c.decode([OmnibarInk.Wire?].self, forKey: .tints).map { $0?.rgb },
                                    hover: try c.decode(OmnibarInk.Wire.self, forKey: .hover).rgb)
        case let kind: throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "no backing \(kind)")
        }
    }

    public nonisolated func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        switch self {
        case .flat(let coverage):
            try c.encode("flat", forKey: .kind)
            // A non-finite coverage reads as 0 either side; JSON has no NaN.
            try c.encode(coverage.isFinite ? coverage : 0, forKey: .coverage)
        case .clear(let hover):
            try c.encode("clear", forKey: .kind)
            try c.encode(OmnibarInk.Wire(hover), forKey: .hover)
        case .glass(let tints, let hover):
            try c.encode("glass", forKey: .kind)
            try c.encode(tints.map { $0.map(OmnibarInk.Wire.init) }, forKey: .tints)
            try c.encode(OmnibarInk.Wire(hover), forKey: .hover)
        }
    }
}

extension AddressBarSurface {
    private nonisolated struct GroundsRequest: Encodable {
        let surface: SurfaceWire
        let backing: Backing
    }

    private nonisolated struct ForSurfaceRequest: Encodable {
        let surface: SurfaceWire
        let backing: Backing
        let secondaryText: OmnibarInk.Wire
    }

    private nonisolated struct BackingRequest: Encodable {
        let glass: Bool
        let transparent: Bool
        let glassTints: [OmnibarInk.Wire?]
        let hoverFill: OmnibarInk.Wire
        let coverage: Double
    }

    /// What draws under the bar's ink for the omnibar look (`tokens.omnibar_ink_backing`).
    @MainActor static func backing(glass: Bool, transparent: Bool, glassTints: [ThemeRGB?], hover: ThemeRGB, coverage: Double) -> Backing {
        let coverage = coverage.isFinite ? coverage : 0
        return OmnibarInk.memo.value("tokens.omnibar_ink_backing",
                                     BackingRequest(glass: glass, transparent: transparent, glassTints: glassTints.map { $0.map(OmnibarInk.Wire.init) },
                                                    hoverFill: OmnibarInk.Wire(hover), coverage: coverage),
                                     as: Backing.self, else: .flat(coverage: coverage))
    }
}

public extension Palette {
    /// The omnibar's ink in the active theme scope and its window (`addressBar`): over the glass under each of
    /// `glassTints` when `glass`, over nothing (the toolbar) when `transparent`, else over the flat fill at `coverage`.
    @MainActor static func omnibarInk(glass: Bool, transparent: Bool, glassTints: [NSColor?], coverage: Double) -> OmnibarInk {
        let tokens = ThemeContext.active ?? ThemeScope.app.tokens
        let backing = AddressBarSurface.backing(glass: glass, transparent: transparent,
                                                glassTints: glassTints.map { $0.flatMap(ThemeRGB.init(srgb:)) },
                                                hover: tokens.hoverFill, coverage: coverage)
        return addressBar.ink(backing, secondaryText: tokens.textSecondary)
    }
}

public extension OmnibarInk {
    /// ``primary`` for AppKit.
    nonisolated var primaryColor: NSColor { primary.nsColor }
    /// ``secondary`` for AppKit.
    nonisolated var secondaryColor: NSColor { secondary.nsColor }
    /// ``icon`` for AppKit.
    nonisolated var iconColor: NSColor { icon.nsColor }
    /// Whether `color` reads on every ground at the text minimum.
    @MainActor func reads(_ color: NSColor) -> Bool {
        ThemeRGB(srgb: color).map {
            Self.memo.value("tokens.omnibar_ink_reads", ReadsRequest(grounds: grounds.map(Wire.init), color: Wire($0)),
                            as: Bool.self, else: false)
        } ?? false
    }
    /// ``icon(on:bare:minimum:)`` for plates of these colors (a color with no sRGB form is left out). `bare`: the
    /// mark also shows with no plate (the star and chip at rest; a badge always has its plate).
    @MainActor func iconColor(on plates: [NSColor], bare: Bool = true) -> NSColor {
        icon(on: plates.compactMap(ThemeRGB.init(srgb:)), bare: bare).nsColor
    }
}

extension ThemeRGB {
    /// `color` in sRGB; nil for a color with no sRGB form (a pattern).
    nonisolated init?(srgb color: NSColor) {
        guard let c = color.usingColorSpace(.sRGB) else { return nil }
        self.init(red: Double(c.redComponent), green: Double(c.greenComponent), blue: Double(c.blueComponent), alpha: Double(c.alphaComponent))
    }
}
