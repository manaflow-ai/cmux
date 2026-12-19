public import CmuxNextDesign
public import CoreGraphics
import AppKit

/// Hand-tuned values of the sidebar's rows (Home, the pinned rows and the workspace list), each a Debug Settings
/// override of the token the rows already read (Lawrence 2026-11-12: "we need to build a ui to fix the ui so i can
/// hand tune the values"). The Sidebar Row Tuner (`debug.sidebarRowTuner`) shows exactly these, live; Debug Settings
/// lists them under Sidebar Rows.
///
/// Every number is a ``ComputedTunable``: with no override it is the value the density (its own token when it sets one:
/// the Density Playground's `sidebar*` keys, ``DensityTokenCatalog``), the text size and the type scale derive (the expression lives once, in its `derive`), so a tuned value never freezes the other densities.
/// In Release the store is inert and every read is its derived default.
public nonisolated struct SidebarRowTuning {
    public nonisolated init() {}
    /// The Debug Settings section, and the tuner's one list.
    public static let section = TunableSection(id: "sidebarRows", title: "Sidebar Rows", symbol: "sidebar.squares.left", order: 13)

    // MARK: Row box

    /// A one-line row's height, list and bands (Home, pinned rows) alike.
    public static let rowHeight = ComputedTunable(
        "sidebarRows.rowHeight", section, "Row height",
        help: "A one-line row's height: workspace rows, group headers, Home and the pinned rows.",
        range: 16...48, code: "SidebarRowTuning.rowHeight") { SidebarRowTokens.current.listRowHeight }
    /// The gap between two rows.
    public static let rowGap = ComputedTunable(
        "sidebarRows.rowGap", section, "Row gap",
        help: "The gap between two rows, list and bands; two lit fills keep it between them.",
        range: 0...12, code: "SidebarRowTuning.rowGap") {
            // A look's `appearance.metrics.sidebarRowGap`, then the density's.
            Metrics.lookOverride(.sidebarRowGap) ?? Metrics.densityToken("sidebarRowGap") ?? Metrics.space1
        }
    /// The gap between a row's fill and the sidebar's edges.
    public static let outerInset = ComputedTunable(
        "sidebarRows.outerInset", section, "Fill to sidebar edge",
        help: "The gap between a row's fill and the sidebar's left and right edges. Default: Home's house centers under the red traffic light, and every row's first glyph or text-only title starts where the house does.",
        range: 0...24, code: "SidebarRowTuning.outerInset") {
            // A look's `appearance.metrics.sidebarRowInset` sets it exactly, ahead of the density.
            if let look = Metrics.lookOverride(.sidebarRowInset) { return look }
            // A custom density's `sidebarRowInset` sets it exactly. Else the fill sits so Home's house, which starts on the
            // content, one content inset in, centers under the red light (Lucas 2026-11-24: the light, the house, a globe
            // and a text-only title on one line; then the whole row moved, not only the glyph, so the house centers under
            // the light at every density). The house is narrower than the light at Ultra-compact and wider at Spacious, so
            // the content starts right of the light's left edge at Ultra-compact and left of it at Spacious. On the 2x pixel grid; the
            // content inset stays the tab's icon inset, so only the fill moves.
            if let token = Metrics.densityToken("sidebarRowInset") { return token }
            let center = TrafficLightsLine.defaultLeadingX() + TrafficLightsLine.buttonSide / 2
            let content = ((center - SidebarStyle.homeGlyphInkWidth / 2) * 2).rounded() / 2
            return max(0, content - SidebarRowTuning.contentInset.value)
        }
    /// The padding between a row's fill and its content.
    public static let contentInset = ComputedTunable(
        "sidebarRows.contentInset", section, "Fill to content",
        help: "Where a row's first glyph or text-only title starts inside its fill, and its last trailing mark ends.",
        range: 0...24, code: "SidebarRowTuning.contentInset") {
            Metrics.lookOverride(.sidebarRowPadding) ?? SidebarDensityTokens.derivedContentInset
        }
    /// A row fill's corner radius.
    public static let cornerRadius = ComputedTunable(
        "sidebarRows.cornerRadius", section, "Fill corner radius",
        help: "The corner radius of every row fill: hover, selection, Home and the pinned rows.",
        range: 0...20, code: "SidebarRowTuning.cornerRadius") { Metrics.densityToken("sidebarCornerRadius") ?? Metrics.tabCornerRadius }
    /// The gap between two sections of the list.
    public static let sectionGap = ComputedTunable(
        "sidebarRows.sectionGap", section, "Section gap",
        help: "The room between two sections of the list (a heading and the rows above it).",
        range: 0...32, code: "SidebarRowTuning.sectionGap") {
            Metrics.densityToken("sidebarSectionGap") ?? (SidebarDensityTokens.isComfortable ? Metrics.space5 : Metrics.space4)
        }

    /// The gap between two bands above the list (Home and the pinned rows).
    public static let bandGap = ComputedTunable(
        "sidebarRows.bandGap", section, "Home to pinned gap",
        help: "The extra room between two bands above the list: Home, then the pinned rows.",
        range: 0...16, code: "SidebarRowTuning.bandGap") { Metrics.densityToken("sidebarBandGap") ?? Metrics.space2 }

    // MARK: Leading glyph

    /// The side every leading glyph's ink fills (``SidebarOpticalGlyph``).
    public static let glyphSize = ComputedTunable(
        "sidebarRows.glyphSize", section, "Glyph size",
        help: "The size every leading glyph's ink fills along its larger side: Home's house, a pin, a globe, a favicon.",
        range: 8...28, code: "SidebarRowTuning.glyphSize") {
            // A tab's icon box at the sidebar's defaults (Compact density, standard text), grown with its text size and
            // density as the workspace favicon grows (Lucas 2026-11-13: Helium's 16 pt favicon beside 12 pt text).
            // A density with its own icon column (`sidebarIconColumn`) takes the ink a tab's icon shows in its box
            // (`Metrics.tabIconSize`): the pack's glyphs fill 11 of 16 of it, so a sidebar item's icon is its tab's size
            // (Lucas 2026-11-14: sidebar items and tabs match 1:1), grown with the sidebar's text size. A density's
            // `sidebarGlyphInk` sets it exactly. Compact and Ultra-compact keep the grid's size.
            guard Metrics.densityToken("sidebarIconColumn") != nil else {
                let atDefaults = CGFloat.iconRowSize(forLabelPointSize: Typography.body.pointSize)
                return (Metrics.iconSize * SidebarStyle.workspaceFaviconSide / max(1, atDefaults)).rounded()
            }
            let atDefaults = CGFloat.iconRowSize(forLabelPointSize: Typography.sidebarTitle.pointSize)
            let ink = Metrics.densityToken("sidebarGlyphInk") ?? Metrics.tabIconSize * 11 / 16
            return (ink * SidebarStyle.workspaceFaviconSide / max(1, atDefaults) * 2).rounded() / 2
        }
    /// The leading icon column's width: a title after a glyph starts one gap after it.
    public static let iconColumn = ComputedTunable(
        "sidebarRows.iconColumn", section, "Icon column width",
        help: "The width of the leading icon column; a title after a glyph starts one gap after it.",
        range: 8...32, code: "SidebarRowTuning.iconColumn") {
            max(SidebarDensityTokens.isComfortable ? LayoutGrid.iconBoxComfortable : LayoutGrid.iconBox, SidebarStyle.iconBox)
        }
    /// The gap between the icon column and the title.
    public static let glyphGap = ComputedTunable(
        "sidebarRows.glyphGap", section, "Glyph to title gap",
        help: "The gap between the leading icon column and the title after it.",
        range: 0...20, code: "SidebarRowTuning.glyphGap") {
            // A browser density's `sidebarIconGap`: its tab's gap from icon to title, so the row's title starts where its
            // tab's does. The compact densities keep the grid's gap.
            Metrics.densityToken("sidebarIconGap") ?? LayoutGrid.gap
        }
    /// How strong a leading glyph draws.
    public static let glyphOpacity = Tunable<Double>.number(
        "sidebarRows.glyphOpacity", section, "Glyph opacity",
        help: "How strong every leading glyph draws (house, pin, globe, workspace icon), on top of its own ink.",
        default: 1, range: 0.2...1, step: 0.01, unit: .fraction, code: "SidebarRowTuning.glyphOpacity")

    // MARK: Text

    /// A row title's size.
    public static let titleSize = ComputedTunable(
        "sidebarRows.titleSize", section, "Title size",
        help: "A row title's point size (Home, pinned and workspace rows).",
        range: 9...20, step: 0.5, code: "SidebarRowTuning.titleSize") { SidebarStyle.derivedTitleFont.pointSize }
    /// A row title's weight.
    public static let titleWeight = Tunable<SidebarTunedWeight>.choice(
        "sidebarRows.titleWeight", section, "Title weight",
        help: "A row title's weight.", default: .regular, code: "SidebarRowTuning.titleWeight")
    /// How strong a row title draws.
    public static let titleOpacity = Tunable<Double>.number(
        "sidebarRows.titleOpacity", section, "Title opacity",
        help: "How strong a row title draws, on top of the theme's sidebar title ink.",
        default: 1, range: 0.2...1, step: 0.01, unit: .fraction, code: "SidebarRowTuning.titleOpacity")
    /// A section or list heading's size ("Workspaces", "Pinned").
    public static let headingSize = ComputedTunable(
        "sidebarRows.headingSize", section, "Heading size",
        help: "A section or list heading's point size (Workspaces, Pinned, a computer's name, a group's name).",
        range: 9...20, step: 0.5, code: "SidebarRowTuning.headingSize") {
            Metrics.densityToken("sidebarHeadingSize") ?? SidebarStyle.derivedHeaderFont.pointSize
        }
    /// A section or list heading's weight.
    public static let headingWeight = Tunable<SidebarTunedWeight>.choice(
        "sidebarRows.headingWeight", section, "Heading weight",
        help: "A section or list heading's weight.", default: .regular, code: "SidebarRowTuning.headingWeight")

    // MARK: Trailing

    /// Every status dot's diameter.
    public static let statusDot = ComputedTunable(
        "sidebarRows.statusDot", section, "Status dot size",
        help: "Every status dot's diameter: unread, needs you, done.",
        range: 4...14, code: "SidebarRowTuning.statusDot") { Metrics.densityToken("sidebarStatusDot") ?? Metrics.space4 }

    /// The numbers, in the tuner's order.
    static var computed: [ComputedTunable] {
        [rowHeight, rowGap, outerInset, contentInset, cornerRadius, sectionGap, bandGap, glyphSize, iconColumn, glyphGap,
         titleSize, headingSize, statusDot]
    }

    /// Every tunable, in the tuner's order (box, glyph, text, trailing).
    public static var all: [TunableDescriptor] {
        [rowHeight.descriptor, rowGap.descriptor, outerInset.descriptor, contentInset.descriptor, cornerRadius.descriptor,
         sectionGap.descriptor, bandGap.descriptor, glyphSize.descriptor, iconColumn.descriptor, glyphGap.descriptor, glyphOpacity.descriptor,
         titleSize.descriptor, titleWeight.descriptor, titleOpacity.descriptor, headingSize.descriptor,
         headingWeight.descriptor, statusDot.descriptor]
    }

    /// Zero-allocation value representing all row-tuner overrides for `SidebarView.RenderState`.
    nonisolated struct Signature: Hashable, Sendable {
        var rowHeight, rowGap, outerInset, contentInset, cornerRadius: TunableValue?
        var sectionGap, bandGap, glyphSize, iconColumn, glyphGap, glyphOpacity: TunableValue?
        var titleSize, titleWeight, titleOpacity, headingSize, headingWeight, statusDot: TunableValue?

        static let inactive = Self()
    }

    /// Every override as set now, in one value: the sidebar lays its rows out again when it changes. While
    /// `TunableStore` is active, each read registers an Observation dependency on its key; while inactive (Release/RC),
    /// it returns `.inactive` directly with zero allocations.
    @MainActor static var signature: Signature {
        let store = TunableStore.shared
        guard store.isActive else { return .inactive }
        return Signature(
            rowHeight: store.override(rowHeight.tunable.key), rowGap: store.override(rowGap.tunable.key),
            outerInset: store.override(outerInset.tunable.key), contentInset: store.override(contentInset.tunable.key),
            cornerRadius: store.override(cornerRadius.tunable.key), sectionGap: store.override(sectionGap.tunable.key),
            bandGap: store.override(bandGap.tunable.key), glyphSize: store.override(glyphSize.tunable.key),
            iconColumn: store.override(iconColumn.tunable.key), glyphGap: store.override(glyphGap.tunable.key),
            glyphOpacity: store.override(glyphOpacity.key), titleSize: store.override(titleSize.tunable.key),
            titleWeight: store.override(titleWeight.key), titleOpacity: store.override(titleOpacity.key),
            headingSize: store.override(headingSize.tunable.key), headingWeight: store.override(headingWeight.key),
            statusDot: store.override(statusDot.tunable.key)
        )
    }
}

/// A row text weight the tuner offers.
public nonisolated enum SidebarTunedWeight: String, Sendable, CaseIterable, Hashable, TunableChoice {
    case light, regular, medium, semibold, bold

    public var tunableTitle: String { rawValue.capitalized }

    /// The AppKit weight.
    var font: NSFont.Weight {
        switch self {
        case .light: .light
        case .regular: .regular
        case .medium: .medium
        case .semibold: .semibold
        case .bold: .bold
        }
    }
}
