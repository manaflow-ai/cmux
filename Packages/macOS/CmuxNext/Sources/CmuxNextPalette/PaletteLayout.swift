import AppKit
import CmuxAgentBrands
import CmuxNextDesign

/// Palette geometry: Yab's field, which takes Raycast's proportions (``Spec``), at the Default density, times the
/// density's one size factor (`Typography.pageDensityScale`), and its type times the text factor
/// (`Typography.pageDensityTextScale`). Default draws the spec's numbers exactly; every other density keeps their
/// proportions. Every value is computed on read, so it follows `DesignSettings.shared` live.
enum PaletteLayout {
    /// Yab's field at the Default density, in points (outputs/2026-12-07-command-palette/yab-palette-spec.md; the
    /// spec's section is beside each group).
    enum Spec {
        // Card (2).
        static let width: CGFloat = 750
        static let bodyHeight: CGFloat = 417
        static let cornerRadius: CGFloat = 26
        // Grid (3): the card edge to the icon column, the icon column, the column to the text, the list inset.
        static let gutter: CGFloat = 16
        static let slot: CGFloat = 22
        static let gap: CGFloat = 12
        static let inset: CGFloat = 8
        // Field (4).
        // 55 with the query 3.5 below the middle: Raycast's query and first header (Lucas 2026-12-08: "fix the
        // spacing"; measured on a 2x recording).
        static let fieldHeight: CGFloat = 55
        static let fieldTextDrop: CGFloat = 3.5
        // 18, not Yab's 20 (Lucas 2026-12-08: a little smaller).
        static let fieldText: CGFloat = 18
        static let magnifierGlyph: CGFloat = 20
        // List (5).
        static let rowHeight: CGFloat = 38
        static let rowText: CGFloat = 13.5
        static let tileGlyph: CGFloat = 14
        static let favicon: CGFloat = 18
        static let headerText: CGFloat = 12
        static let firstHeaderTop: CGFloat = 4
        static let headerTop: CGFloat = 12
        static let headerBottom: CGFloat = 6
        // Key caps (5, KeyGlyphs at 13.5).
        static let keyPlate: CGFloat = 20
        static let keyPadding: CGFloat = 4
        static let keyCornerRadius: CGFloat = 5
        static let keyGap: CGFloat = 2
        // Foot (6).
        static let footRoom: CGFloat = 50
        static let footPill: CGFloat = 36
        static let footInset: CGFloat = 8
        static let footPillPadding: CGFloat = 4
        static let footButtonLeading: CGFloat = 14
        static let footButtonTrailing: CGFloat = 12
        static let footKeysTrailing: CGFloat = 5
        static let footWordsToKeys: CGFloat = 6
        static let hintWordsToKeys: CGFloat = 8
        // Actions panel (7).
        static let menuWidth: CGFloat = 350
        static let menuCornerRadius: CGFloat = 18
        static let menuRowHeight: CGFloat = 36
        static let menuSearchHeight: CGFloat = 48
        static let menuSubjectTop: CGFloat = 10
        static let menuSubjectBottom: CGFloat = 4
        static let menuGlyph: CGFloat = 16
        static let menuSpacer: CGFloat = 16
        static let menuDividerPadding: CGFloat = 4
    }

    /// The density's size factor over Default (1 at Default).
    static var sizeScale: CGFloat { Typography.pageDensityScale }
    /// The text factor over Default's text (1 at Default; Text Size and a density's own font size change it).
    static var typeScale: CGFloat { Typography.pageDensityTextScale }
    /// A spec length at this density, on whole points.
    static func length(_ value: CGFloat) -> CGFloat { (value * sizeScale).rounded() }
    /// A spec corner at this density, on the half-point grid.
    static func corner(_ value: CGFloat) -> CGFloat { (value * sizeScale * 2).rounded() / 2 }
    /// A spec text size at this text factor, on the half-point grid.
    static func textSize(_ value: CGFloat) -> CGFloat { (value * typeScale * 2).rounded() / 2 }

    // MARK: Type

    /// The query (spec 4: system 20, regular).
    static var fieldFont: NSFont { Typography.system(.default, size: textSize(Spec.fieldText)) }
    /// Row titles, details, kind labels, foot buttons and the Actions panel's rows (system 13.5, regular).
    static var rowFont: NSFont { Typography.system(.default, size: textSize(Spec.rowText)) }
    /// A title's matched letters, and a key cap's letters (KeyGlyphs: 13.5 medium).
    static var rowEmphasizedFont: NSFont { emphasized(textSize(Spec.rowText)) }
    /// Section headers and the Actions panel's subject (system 12, regular).
    static var headerFont: NSFont { Typography.system(.default, size: textSize(Spec.headerText)) }

    /// The emphasized body face (`Typography.bodyEmphasized`, medium) at `size`. AppKit keeps its own cache of
    /// fonts by descriptor, so no cache here.
    static func emphasized(_ size: CGFloat) -> NSFont {
        NSFont(descriptor: Typography.bodyEmphasized.fontDescriptor, size: size)
            ?? Typography.system(.default, size: size, weight: TypeScale.emphasis)
    }

    /// SF Symbols draw a glyph box about 1.2 times their point size; the spec gives glyph boxes (Yab draws its own
    /// icons at size times 1.35, spec 3). An estimate, not measured per symbol.
    static func symbolPointSize(glyph: CGFloat) -> CGFloat { corner(glyph / 1.2) }
    /// The field's magnifier: a 20 pt glyph.
    static var magnifierPointSize: CGFloat { symbolPointSize(glyph: Spec.magnifierGlyph) }
    /// A row's glyph in its tile: 14 pt.
    static var tileSymbolPointSize: CGFloat { symbolPointSize(glyph: Spec.tileGlyph) }
    /// An Actions panel row's glyph: 16 pt.
    static var menuSymbolPointSize: CGFloat { symbolPointSize(glyph: Spec.menuGlyph) }

    // MARK: Card

    /// The result list's column: the card's width.
    static var listWidth: CGFloat { length(Spec.width) }
    /// The v2 category rail left of the list (`PaletteV2Look.rail`); zero otherwise. The panel's experiments are the
    /// open palette's (`PaletteModel.experiments`, read on every open); all off, the panel is today's.
    static func railWidth(_ experiments: PaletteExperiments) -> CGFloat {
        experiments.look.showsRail ? (listWidth * 0.3).rounded() : 0
    }
    /// The detail pane right of the list (`experiments.palettePreview`); zero otherwise.
    static func previewWidth(_ experiments: PaletteExperiments) -> CGFloat {
        experiments.preview ? (listWidth * 0.75).rounded() : 0
    }
    /// The v2 scope bar under the field (`PaletteV2Look.scoped`); zero otherwise.
    static func scopeBarHeight(_ experiments: PaletteExperiments) -> CGFloat {
        experiments.look.showsScopeBar ? rowHeight : 0
    }
    /// Today's panel width (every experiment off).
    static var width: CGFloat { width(PaletteExperiments()) }
    static func width(_ experiments: PaletteExperiments) -> CGFloat {
        railWidth(experiments) + listWidth + previewWidth(experiments)
    }
    /// How far the query sits below the field row's middle: 3.5 pt.
    static var fieldTextDrop: CGFloat { length(Spec.fieldTextDrop) }
    /// The field row: 55 pt, and the taller line of a larger text.
    static var searchHeight: CGFloat { length(Spec.fieldHeight) + textGrowth(fieldFont) }
    /// Everything under the field: the list and the foot (417 pt). Fixed: it does not change with the result count.
    static var bodyHeight: CGFloat { length(Spec.bodyHeight) }
    /// A result row: 38 pt; a look's `appearance.metrics.paletteRowHeight` wins.
    static var rowHeight: CGFloat { Metrics.lookOverride(.paletteRowHeight) ?? length(Spec.rowHeight) + textGrowth(rowFont) }
    /// A section header's text line.
    static var headerTextHeight: CGFloat { ceil(lineHeight(headerFont)) }
    /// A section header after the first: 12 above its text, 6 below.
    static var headerRowHeight: CGFloat { length(Spec.headerTop) + headerTextHeight + headerBottom }
    /// The first section header: 4 above its text, 6 below.
    static var firstHeaderRowHeight: CGFloat { length(Spec.firstHeaderTop) + headerTextHeight + headerBottom }
    /// The room under a section header's text.
    static var headerBottom: CGFloat { length(Spec.headerBottom) }
    /// The foot's band: 50 pt.
    static var footerHeight: CGFloat { length(Spec.footRoom) + textGrowth(rowFont) }
    /// The list inset: the gap at the rows' sides, above the first and below the last. The row highlight lives inside it.
    static var listInset: CGFloat { length(Spec.inset) }
    /// The list's band: the body less the foot.
    static var listHeight: CGFloat { bodyHeight - footerHeight }
    /// The concentric corner radius of a shape `inset` points inside a shape of radius `outer`
    /// (`outer - inset`, clamped to `0`, and at most half the shorter side of `size` when given).
    static func nestedCornerRadius(in outer: CGFloat = cornerRadius, inset: CGFloat, fitting size: CGSize? = nil) -> CGFloat {
        Metrics.cornerRadius(nestedIn: outer, inset: inset, size: size)
    }
    /// The scope chip's inset from the card's top and leading edges: matches the list inset so the chip
    /// aligns with the rows below and nests concentrically inside the card's corner.
    static var scopeChipInset: CGFloat { listInset }
    /// A scope or token chip's corner: concentric with the card's corner across its inset.
    static func scopeChipCornerRadius(fitting size: CGSize? = nil) -> CGFloat {
        nestedCornerRadius(inset: scopeChipInset, fitting: size)
    }
    /// A row highlight's corner (the selected row, a hovered one, a rail row): concentric with the card's
    /// corner across the list inset, continuous, clamped to half the row height.
    static var rowCornerRadius: CGFloat {
        nestedCornerRadius(inset: listInset, fitting: CGSize(width: max(0, listWidth - listInset * 2), height: rowHeight))
    }
    /// The card's corner: 26 pt, continuous.
    static var cornerRadius: CGFloat { corner(Spec.cornerRadius) }
    /// Today's panel height (every experiment off).
    static var height: CGFloat { height(PaletteExperiments()) }
    static func height(_ experiments: PaletteExperiments) -> CGFloat {
        searchHeight + scopeBarHeight(experiments) + bodyHeight
    }
    /// The card edge to the icon column, and to everything at the right end (the gutter).
    static var gutter: CGFloat { length(Spec.gutter) }
    static var horizontalPadding: CGFloat { gutter }
    /// Where everything at a row's or the field's right ends (a key, a kind label, the field's
    /// "Search Workspaces ⇥" hint), from the panel's right edge: the gutter, as the icons start on the left.
    static var trailingInset: CGFloat { gutter }
    /// The icon column and a row's icon tile: 22 pt.
    static var iconBox: CGFloat { length(Spec.slot) }
    /// The icon column to the text, and between a row's items: 12 pt.
    static var iconGap: CGFloat { length(Spec.gap) }
    /// The icon tile's inset inside its row highlight: the smaller of its horizontal and vertical gaps.
    static var tileInset: CGFloat { max(0, min(gutter - listInset, (rowHeight - iconBox) / 2)) }
    /// An icon tile's corner: concentric with its row highlight across ``tileInset``.
    static var tileCornerRadius: CGFloat {
        nestedCornerRadius(in: rowCornerRadius, inset: tileInset, fitting: CGSize(width: iconBox, height: iconBox))
    }
    /// A page's favicon in its tile: 18 pt, concentric with the tile across its inset.
    static var faviconSize: CGFloat { length(Spec.favicon) }
    static var faviconCornerRadius: CGFloat {
        nestedCornerRadius(in: tileCornerRadius, inset: max(0, (iconBox - faviconSize) / 2),
                           fitting: CGSize(width: faviconSize, height: faviconSize))
    }
    /// A row glyph's box in its tile: 14 pt.
    static var tileGlyph: CGFloat { length(Spec.tileGlyph) }

    /// How far below the top of a `height` tall window the card's top sits (spec 2): 18% down a window up to 1050 pt
    /// tall, 189 plus half of the rest on a taller one, never below the centered place and at least 16 from the top.
    static func cardTop(in height: CGFloat, card: CGFloat) -> CGFloat {
        let placed = height <= 1050 ? (height * 0.18).rounded() : 189 + (height - 1050) / 2
        return max(16, min(placed, ((height - card) / 2).rounded()))
    }

    /// Transparent margin around the panel so the shadow is never clipped by the window.
    static var shadowMargin: CGFloat { Metrics.space6 * 2 }

    /// Today's window (every experiment off).
    static var windowSize: CGSize { windowSize(PaletteExperiments()) }
    static func windowSize(_ experiments: PaletteExperiments) -> CGSize {
        CGSize(width: width(experiments) + 2 * shadowMargin, height: height(experiments) + 2 * shadowMargin)
    }

    // MARK: Key caps

    /// A key plate: 20 pt high, and as wide for one glyph or letter.
    static var keycapSize: CGFloat { max(length(Spec.keyPlate), ceil(lineHeight(rowEmphasizedFont)) + length(2)) }
    /// A plate's side padding for a word ("esc").
    static var keycapPadding: CGFloat { length(Spec.keyPadding) }
    /// A plate's corner: 5 pt.
    static var keycapCornerRadius: CGFloat { corner(Spec.keyCornerRadius) }
    /// The gap between plates: 2 pt.
    static var keycapGap: CGFloat { length(Spec.keyGap) }

    // MARK: Foot

    /// The foot's pill: 36 pt high (Raycast's, Lucas 2026-12-08), 8 from the card's right and bottom edges.
    static var footPillHeight: CGFloat { length(Spec.footPill) + textGrowth(rowFont) }
    static var footInset: CGFloat { length(Spec.footInset) }
    /// The room between the pill's edge and its buttons: 4 pt, so a hovered button is Raycast's concentric capsule.
    static var footPillPadding: CGFloat { length(Spec.footPillPadding) }
    static var footButtonLeading: CGFloat { length(Spec.footButtonLeading) }
    static var footButtonTrailing: CGFloat { length(Spec.footButtonTrailing) }
    /// A button's key plates to its trailing end: 5 pt, so the last plate sits 7 from the pill's end.
    static var footKeysTrailing: CGFloat { length(Spec.footKeysTrailing) }
    static var footWordsToKeys: CGFloat { length(Spec.footWordsToKeys) }
    /// The field's right end hint: its words to its key.
    static var hintWordsToKeys: CGFloat { length(Spec.hintWordsToKeys) }

    // MARK: Actions panel

    static var actionsMenuWidth: CGFloat { length(Spec.menuWidth) }
    static var actionsMenuCornerRadius: CGFloat { corner(Spec.menuCornerRadius) }
    /// An Actions panel row's corner: concentric with the Actions panel across the list inset.
    static var actionsMenuRowCornerRadius: CGFloat { nestedCornerRadius(in: actionsMenuCornerRadius, inset: listInset) }
    static var actionsMenuRowHeight: CGFloat { length(Spec.menuRowHeight) + textGrowth(rowFont) }
    static var actionsMenuSearchHeight: CGFloat { length(Spec.menuSearchHeight) + textGrowth(rowFont) }
    /// The subject line: 10 above its text, 4 below.
    static var actionsMenuSubjectHeight: CGFloat {
        length(Spec.menuSubjectTop) + headerTextHeight + length(Spec.menuSubjectBottom)
    }
    static var actionsMenuSubjectTop: CGFloat { length(Spec.menuSubjectTop) }
    static var actionsMenuGlyph: CGFloat { length(Spec.menuGlyph) }
    static var actionsMenuSpacer: CGFloat { length(Spec.menuSpacer) }
    static var actionsMenuDividerPadding: CGFloat { length(Spec.menuDividerPadding) }

    // MARK: Text growth

    /// What a band grows by when its text draws larger than the size factor carries (Text Size, a density's own
    /// font size): the extra line height of `font` over the same face at the size factor, on whole points. 0 at
    /// Default. A face's line height scales with its point size, so the smaller face is arithmetic, not a font made
    /// per row: a font made and dropped like that can come back nil (`CheckedFont`, #20557).
    static func textGrowth(_ font: NSFont) -> CGFloat {
        let ratio = typeScale / max(sizeScale, 0.01)
        guard ratio > 1 else { return 0 }
        return max(0, ceil(lineHeight(font) * (1 - 1 / ratio)))
    }

    private static func lineHeight(_ font: NSFont) -> CGFloat {
        font.ascender - font.descender + font.leading
    }

    /// Every text size the palette draws in; a change in any of them restyles its labels.
    static var textSizes: [CGFloat] {
        [fieldFont, rowFont, headerFont, Typography.body, Typography.bodyEmphasized, Typography.caption, Typography.header,
         Typography.search, Typography.shortcut]
            .map(\.pointSize)
    }
}

extension NSView {
    /// `rect` on whole backing pixels, for a text field's frame set from `layout()` (cx-wcej; see
    /// `PaletteText.height`).
    func pixelAligned(_ rect: NSRect) -> NSRect {
        backingAlignedRect(rect, options: [.alignMinXNearest, .alignMinYNearest, .alignWidthNearest, .alignHeightNearest])
    }
}

/// Label helpers so every text view uses Design typography.
enum PaletteText {
    /// `font` is read again on `PaletteLabel.refreshFont()`, so a label follows a text size or
    /// density change made while the palette exists.
    static func label(_ font: @autoclosure @escaping @MainActor () -> NSFont, tone: PaletteTone? = .primary) -> PaletteLabel {
        let field = PaletteLabel(labelWithString: "")
        field.fontSource = font
        field.font = font()
        field.tone = tone
        field.lineBreakMode = .byTruncatingTail
        field.maximumNumberOfLines = 1
        field.cell?.truncatesLastVisibleLine = true
        return field
    }

    /// A text field's height for a frame set from `layout()`: its cell's height without bounds,
    /// up to whole backing pixels. Not `intrinsicContentSize`, which for a truncating label
    /// depends on the field's current frame: at some scales a row set 14 points, read back 13,
    /// set 13, read 14, and each change asked for another pass until AppKit threw "more Layout
    /// Window passes than there are views in the window" (cx-wcej).
    static func height(_ field: NSTextField) -> CGFloat {
        let unbounded = NSRect(x: 0, y: 0, width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        let natural = field.cell?.cellSize(forBounds: unbounded).height ?? field.intrinsicContentSize.height
        let scale = field.window?.backingScaleFactor ?? WindowlessScale.current ?? 2
        return ceil(natural * scale) / scale
    }

    /// The y of a `height`-tall frame for `field` (in its superview's unflipped coordinates) that puts
    /// the middle of its capitals on `midY`. Centering the frame (the line box) instead puts text of
    /// different sizes on different lines: the box's room above the capitals and below the baseline
    /// differ, and by a different amount at each size, so the footer's 13 pt "Run Command" sat lower
    /// than its 11 pt "Search" and "Actions" (#48512). The baseline comes from the field itself
    /// (`firstBaselineOffsetFromTop`, at `height`), so it holds for any font the label draws in.
    static func capCenteredY(_ field: NSTextField, height: CGFloat, midY: CGFloat) -> CGFloat {
        guard let font = field.font else { return midY - height / 2 }
        if field.frame.height != height { field.setFrameSize(NSSize(width: field.frame.width, height: height)) }
        return midY - font.capHeight / 2 - (height - field.firstBaselineOffsetFromTop)
    }

    /// Width that shows the whole string. `intrinsicContentSize` of a
    /// truncating label is unreliable after its value changes. At least the cell's own width
    /// without bounds, which adds its text padding: `space2` alone is less than that padding at
    /// Ultra-compact, and "Search", "Open" and "Actions" truncated there (#26606).
    static func fittingWidth(_ field: NSTextField) -> CGFloat {
        let unbounded = NSRect(x: 0, y: 0, width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        let cell = ceil(field.cell?.cellSize(forBounds: unbounded).width ?? 0)
        return max(cell, ceil(field.attributedStringValue.size().width) + Metrics.space2)
    }

    /// How far a label's cell draws its text in from the frame's side: the frame of a right-aligned
    /// label ends that far past the text's right end.
    static func textInset(_ field: NSTextField) -> CGFloat {
        let unbounded = NSRect(x: 0, y: 0, width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        let cell = field.cell?.cellSize(forBounds: unbounded).width ?? 0
        return max(0, (cell - field.attributedStringValue.size().width) / 2)
    }

    /// Configured SF Symbol images, made once per name and size: rows are
    /// reconfigured on every open and scroll, and each lookup plus
    /// configuration costs a millisecond or more in the symbol catalog.
    /// Tinting is per image view (`contentTintColor`), so one image serves
    /// every row. Bounded by the catalog's symbol names.
    private static let symbolCacheLimit = 1_024
    private static var symbols: (entries: [SymbolKey: NSImage], order: [SymbolKey], head: Int) = ([:], [], 0)
    private struct SymbolKey: Hashable {
        let name: String
        let size: CGFloat
    }

    static func symbol(_ name: String, size: CGFloat) -> NSImage? {
        let key = SymbolKey(name: name, size: size)
        if let cached = symbols.entries[key] { return cached }
        let configuration = NSImage.SymbolConfiguration(pointSize: size, weight: .regular)
        guard let image = NSImage.packOverride(forSymbol: name, pointSize: size)
            ?? NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(configuration)
            // `brand:<id>`: a brand's mark (GitHub) as a template, tinted like the symbols, its circle as wide as a symbol's ring.
            ?? (name.hasPrefix("brand:") ? AgentBrandCatalog.templateImage(brand: String(name.dropFirst(6)), size: size, fill: 1) : nil) else {
            return nil
        }
        while symbols.entries.count >= Self.symbolCacheLimit, symbols.head < symbols.order.count {
            symbols.entries.removeValue(forKey: symbols.order[symbols.head])
            symbols.head += 1
        }
        if symbols.head >= Self.symbolCacheLimit {
            symbols.order.removeFirst(symbols.head)
            symbols.head = 0
        }
        symbols.entries[key] = image
        symbols.order.append(key)
        return image
    }
}
