public import AppKit
import CmuxNextDesignTokens

/// The top row's horizontal rhythm: the traffic lights, the toolbar band (sidebar toggle, Back,
/// Forward) and the sidebar's +, with one rule set at every density (Lucas 2026-11-10: "make sure
/// that they are all relatively proportional in terms of positioning and spacing throughout all the
/// different modes"; Lawrence 2026-11-11, msg 29542: "spacing between traffic lights/sidebar and
/// back/forth needs to be perfectly even at all density sizes").
///
/// - The lights sit as far from the window's left edge as from its top (``TrafficLightsLine``).
/// - The lights, the toggle's glyph, Back's and Forward's stand one ``glyphGap`` apart, ink to ink, as in cmux
///   classic (Lawrence 2026-11-11: "make it look like that"), measured from each glyph's drawn ink
///   (``slots(side:gap:glyphs:)``), so the gaps stay even at every density and with any glyph.
/// - Every top-row button is the sidebar +'s height (``buttonSide``) and at most as wide, and the chrome's other
///   buttons take it too (`TitlebarBandButton.side`); a button whose narrow glyph sits closer than that to its
///   neighbor's is narrower, so the buttons tile the band with no overlap and no dead gap between them.
public struct TopRowSpacing {
    public init() {}

    /// Every top-row button's height and largest width: the band's toggle, Back and Forward, and the sidebar's +.
    /// A look's `appearance.metrics.toolbarButtonSize` sets it; unset, the sidebar header's height.
    public static var buttonSide: CGFloat { Metrics.lookOverride(.toolbarButtonSize) ?? Metrics.sidebarHeaderHeight }

    /// Classic's 6 pt between its 20 pt buttons, three tenths of a button on the half-point grid.
    /// A look's `appearance.metrics.toolbarButtonGap` sets it.
    public static var groupGap: CGFloat { Metrics.lookOverride(.toolbarButtonGap) ?? spacing.groupGap }

    /// The one ink gap between the lights and the toggle's glyph and between consecutive glyphs: classic's
    /// button gap plus two margins of an arrow (``glyphExtent``) in its button.
    public static var glyphGap: CGFloat {
        // `window.topRowSpacing` derives the gap from its own group gap; a look's gap stands in for it here.
        guard let gap = Metrics.lookOverride(.toolbarButtonGap) else { return spacing.glyphGap }
        return gap + max(0, buttonSide - glyphExtent)
    }

    /// The top row's one glyph height (Lucas 2026-11-11: the toggle, the arrows and the + were three sizes, "make
    /// them proportional/same size, especially the arrows"): the +'s extent, so every glyph's ink is this tall.
    public static var glyphExtent: CGFloat { Metrics.addGlyphExtent }
    /// The box Chrome's arrows draw in: their ink is 0.6 of it (design/icons/chromium manifest, 14.4 of the 24 grid).
    public static var arrowIconSize: CGFloat { spacing.arrowIconSize }
    /// The panel toggle's point size: its ink stands about 0.95 of it tall (SidebarToggleGlyph).
    public static var toggleGlyphPointSize: CGFloat { spacing.toggleGlyphPointSize }

    /// `window.topRowSpacing`: the sizes the button side and the glyph extent derive.
    private static var spacing: Spacing {
        DesignCore().value("window.topRowSpacing", SpacingRequest(buttonSide: buttonSide, glyphExtent: glyphExtent),
                           else: Spacing(groupGap: 0, glyphGap: 0, arrowIconSize: glyphExtent, toggleGlyphPointSize: glyphExtent))
    }

    private nonisolated struct SpacingRequest: Encodable {
        let buttonSide, glyphExtent: CGFloat
    }

    private nonisolated struct Spacing: Decodable {
        let groupGap, glyphGap, arrowIconSize, toggleGlyphPointSize: CGFloat
    }

    /// Where one glyph's ink sits in its image (``GlyphInkMeasure``).
    public nonisolated struct Glyph: Equatable, Sendable {
        /// The image's width.
        public var imageWidth: CGFloat
        /// The ink's leading and trailing x in the image.
        public var ink: ClosedRange<CGFloat>

        /// - Parameter imageWidth: The image's width.
        /// - Parameter ink: The ink's horizontal extent in the image.
        public init(imageWidth: CGFloat, ink: ClosedRange<CGFloat>) {
            self.imageWidth = imageWidth
            self.ink = ink
        }
    }

    /// The band's buttons at full width: each button's x and width (the first starts at 0), the
    /// band's full width, and the first glyph's leading ink inset from the band's origin.
    public nonisolated struct Slots: Equatable, Sendable {
        /// Each button's leading x and width, in band order.
        public var frames: [(x: CGFloat, width: CGFloat)]
        /// The band's full width: its last button's trailing edge.
        public var width: CGFloat
        /// How far the first glyph's ink sits right of the band's origin.
        public var leadingInk: CGFloat

        public static func == (lhs: Slots, rhs: Slots) -> Bool {
            lhs.width == rhs.width && lhs.leadingInk == rhs.leadingInk
                && lhs.frames.map(\.x) == rhs.frames.map(\.x) && lhs.frames.map(\.width) == rhs.frames.map(\.width)
        }
    }

    /// Lays the band's buttons out so consecutive glyphs sit `gap` apart, ink to ink, each button
    /// centered on its image and at most `side` wide, bounded by the midpoints between its glyph and
    /// its neighbors' (`window.topRowSlots`).
    /// - Parameter side: The buttons' largest width (``buttonSide``).
    /// - Parameter gap: The ink gap between consecutive glyphs (``glyphGap``).
    /// - Parameter glyphs: Each button's glyph, in band order.
    /// - Returns: The buttons' frames, the band's width and its first glyph's ink inset.
    public static func slots(side: CGFloat, gap: CGFloat, glyphs: [Glyph]) -> Slots {
        DesignCore().value("window.topRowSlots", SlotsRequest(side: side, gap: gap, glyphs: glyphs),
                           else: Slots(frames: [], width: 0, leadingInk: 0))
    }

    private nonisolated struct SlotsRequest: Encodable {
        let side, gap: CGFloat
        let glyphs: [Glyph]
    }

    /// The gap from the lights' trailing edge to the band: `gap` less the toggle glyph's ink inset in
    /// the band, so the glyph sits `gap` right of the lights. Never under `space1`, so the button
    /// stays clear of the lights (`window.topRowLeadingGap`).
    /// - Parameter gap: The ink gap after the lights (``glyphGap``).
    /// - Parameter leadingInk: The toggle glyph's ink inset from the band's origin (``Slots/leadingInk``).
    public static func leadingGap(gap: CGFloat, leadingInk: CGFloat) -> CGFloat {
        DesignCore().value("window.topRowLeadingGap", LeadingGapRequest(gap: gap, leadingInk: leadingInk, space1: Metrics.space1),
                           else: gap)
    }

    private nonisolated struct LeadingGapRequest: Encodable {
        let gap, leadingInk, space1: CGFloat
    }
}

/// cmux-design-core's `Glyph`: `{imageWidth, ink: [lower, upper]}`.
nonisolated extension TopRowSpacing.Glyph: Codable {
    private enum CodingKeys: String, CodingKey { case imageWidth, ink }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let ink = try container.decode([CGFloat].self, forKey: .ink)
        guard ink.count == 2, ink[0] <= ink[1] else {
            throw DecodingError.dataCorruptedError(forKey: .ink, in: container, debugDescription: "ink is [lower, upper]")
        }
        self.init(imageWidth: try container.decode(CGFloat.self, forKey: .imageWidth), ink: ink[0]...ink[1])
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(imageWidth, forKey: .imageWidth)
        try container.encode([ink.lowerBound, ink.upperBound], forKey: .ink)
    }
}

/// cmux-design-core's `Slots`: `{frames: [{x, width}], width, leadingInk}`.
nonisolated extension TopRowSpacing.Slots: Codable {
    private enum CodingKeys: String, CodingKey { case frames, width, leadingInk }

    private struct Frame: Codable {
        let x, width: CGFloat
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(frames: try container.decode([Frame].self, forKey: .frames).map { ($0.x, $0.width) },
                  width: try container.decode(CGFloat.self, forKey: .width),
                  leadingInk: try container.decode(CGFloat.self, forKey: .leadingInk))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(frames.map { Frame(x: $0.x, width: $0.width) }, forKey: .frames)
        try container.encode(width, forKey: .width)
        try container.encode(leadingInk, forKey: .leadingInk)
    }
}
