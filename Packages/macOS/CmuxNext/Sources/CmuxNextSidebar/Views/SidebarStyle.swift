import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// Sidebar sizes and fonts, derived only from CmuxNextDesign tokens
/// (`Metrics`, `Typography`). Hierarchy comes from weight and gray level.
enum SidebarStyle {
    static var horizontalInset: CGFloat { SidebarDensityTokens.horizontalInset }
    /// The padding between a row's fill and its content (`SidebarDensityTokens.contentInset`): where the first glyph
    /// or text-only title starts and the last trailing box ends; 8 pt at Default, where the rows match the Codex
    /// sidebar (`SidebarRowTokens.matchesCodex`), else even on all four sides.
    static var contentInset: CGFloat { SidebarDensityTokens.contentInset }
    /// Every row highlight ends on the same outer inset.
    static var rowTrailingTrim: CGFloat { rowEdgeGap - horizontalInset }
    /// The gap between a row's fill and the sidebar's trailing edge: the same as its leading inset, so a
    /// highlight sits inside the sidebar with an even gap on both sides, as ChatGPT's does (8 pt beside its
    /// 30 pt row; ours is 6 compact, 8 comfortable). Leo 2026-11-02: "CHATGPT HAS A SLIGHT GAP" / "WE DON'T".
    /// Replaced Leo 2026-10-27's 1.5 pt ("one or two pixels, 1.5"). Content columns do not change the fill edge.
    static var rowEdgeGap: CGFloat { horizontalInset }
    /// The plain sidebar background between a row's trailing edge and the curved main-pane card: the
    /// same gap as `rowEdgeGap`, so a selected row stops as far short of the card as of a flat
    /// sidebar's edge, with no resize line or chrome shade in the band.
    static var rowToPaneGap: CGFloat { rowEdgeGap }
    static var rowCornerRadius: CGFloat { SidebarDensityTokens.rowCornerRadius }
    /// Black over the sidebar so it reads a step dimmer than the panes beside it, as the Codex sidebar's
    /// under-surface does (https://github.com/manaflow-ai/cmux/issues/39956): `sidebar.surfaceDim.dark` or `.light` for the
    /// theme. nil when it is 0, or when the chrome around a curved main pane is already shaded (`appearance.sidebarSurface`
    /// separate), so the sidebar never takes two shades. Call inside the view's theme scope.
    static var surfaceDim: NSColor? {
        Palette.sidebarDim(dark: SidebarTunables.surfaceDimDark.value, light: SidebarTunables.surfaceDimLight.value)
    }
    /// The sidebar's ground as it shows: its background under ``surfaceDim`` (no dim under a user sidebar color),
    /// for what paints the ground's own color (a badge's cutout ring, the Needs-You tray's backing, a favicon's
    /// ground) so it does not show as a lighter patch on the dimmed sidebar. Call inside the view's theme scope.
    static var ground: NSColor {
        let base = Palette.sidebarBackground.usingColorSpace(.sRGB) ?? Palette.sidebarBackground
        guard Palette.surfaceOverride(.sidebar) == nil, let dim = surfaceDim?.alphaComponent, dim > 0 else { return base }
        // Black at `dim` over `base`, composited (premultiplied), so a translucent ground keeps its color.
        let a = base.alphaComponent, out = dim + a * (1 - dim)
        guard out > 0 else { return base }
        let k = a * (1 - dim) / out
        return NSColor(srgbRed: base.redComponent * k, green: base.greenComponent * k, blue: base.blueComponent * k, alpha: out) // colour-allow: Palette.sidebarBackground composited under surfaceDim, no raw value
    }
    /// Height of a placeholder row's bar (about a caption's x-height).
    static var placeholderBarHeight: CGFloat { Metrics.space3 }
    /// Placeholder bar widths, as shares of the title width.
    static let placeholderFractions: [CGFloat] = [0.72, 0.5, 0.62]
    /// Icon frame; the glyph inside is `kindGlyphSize`. A browser density's icon column (`sidebarIconColumn`, the tab's
    /// icon box) when it sets one, so Home, pinned and workspace rows share the tab's icon box at every title size.
    static var iconBox: CGFloat {
        guard let side = Metrics.densityToken("sidebarIconColumn") else { return leadingGlyphSide + Metrics.space2 }
        return side + (SidebarDensityTokens.isComfortable ? Metrics.space2 : 0) + SidebarDensityTokens.textSize.glyphStep
    }
    /// A leading glyph drawn at a fixed side (a pin, a header's leading icon): the small icon size plus the
    /// `sidebar.textSize` step, so it grows with the text beside it. Trailing marks keep `Metrics.smallIconSize`.
    static var leadingGlyphSide: CGFloat { Metrics.smallIconSize + SidebarDensityTokens.textSize.glyphStep }
    /// A sidebar text style at the `sidebar.textSize` step (Lawrence msg 17752): `base`'s size plus
    /// ``SidebarTextSize/textStep``, at `weight`. The default size returns `base` itself.
    ///
    /// Row layout reads titles and details on every pass, so the font comes from `Typography.system`, which
    /// keeps one font per (design, size, weight) for the process (`CheckedFont`): no font object is made per row
    /// layout, and no sidebar cache is needed (a590's review). A text size or type scale change asks for a new size.
    static func sized(_ base: NSFont, weight: NSFont.Weight) -> NSFont {
        let step = SidebarDensityTokens.textSize.textStep
        guard step != 0 else { return base }
        return Typography.system(.default, size: base.pointSize + step, weight: weight)
    }
    /// The center x of the one leading icon column (Leo 2026-10-28: "the alignment"), one `iconColumnBox` wide, in a row
    /// whose leading slot starts at `leading`: where the `centered` look centers a glyph's ink.
    static func iconColumnCenterX(leading: CGFloat) -> CGFloat { leading + iconColumnBox / 2 }
    /// The Debug `sidebar.leadingColumn` look: where a glyph's ink sits in the icon column.
    static var leadingColumnLook: SidebarLeadingColumnLook { SidebarLeadingColumnLook.tunable.value }
    /// A text-only row keeps the icon column empty, so its title starts at the text x (the `slotted` look only).
    static var textOnlyKeepsIconSlot: Bool { leadingColumnLook == .slotted }
    /// The rule a workspace row's leading glyph takes (Lawrence msg 19643, "left alignment here is bad"): the x of a
    /// glyph drawn with `ink` (its drawn extent, in the glyph's own coordinates) in the icon column whose box starts at
    /// `leading`. The ink starts on the box's leading edge, the row inset, so a favicon, an emoji and a symbol start on
    /// the left edge text-only titles start on; the `centered` look centers it instead. Home's glyph and the pin take
    /// the same rule (`bandGlyphX`). Callers snap the result to their pixel grid.
    static func iconColumnGlyphX(leading: CGFloat, ink: CGRect) -> CGFloat {
        leadingColumnLook == .centered ? iconColumnCenterX(leading: leading) - ink.midX : leading - ink.minX
    }
    /// The x of a band row's leading glyph (Home's house, another built-in's glyph, a pinned row's pin) drawn with
    /// `ink`, in the icon column whose box starts at `leading`: the workspace rows' rule (`iconColumnGlyphX`), so its
    /// ink starts on the row inset where text-only titles and workspace icons start, and glyphs of every ink width
    /// share that left edge. Lawrence 2026-11-09 ("home/pin icons not left aligned with 'Fix…'"): centering each ink in
    /// the column (#38061) put the house and the pins 2 to 4 pt right of the titles below them.
    static func bandGlyphX(leading: CGFloat, ink: CGRect) -> CGFloat {
        iconColumnGlyphX(leading: leading, ink: ink)
    }
    /// The leading icon column's box (grid.md 3: 16 compact, 20 comfortable, wider when the text size grows the
    /// glyph). Leading icon frames take this box and draw their glyph, at its own `iconBox` size, centered in it,
    /// so the text column is one 8 pt gap after the frame at both densities.
    static var iconColumnBox: CGFloat {
        // `columns(rowWidth:)`'s icon box, read without the grid's trailing insets (they read the row inset, which reads
        // the glyph size, which reads this).
        SidebarColumns.iconBox(comfortable: SidebarDensityTokens.isComfortable, minIconBox: iconBox, override: iconColumnOverride)
    }
    /// A workspace row's leading glyph: the size an icon takes beside the
    /// row title (cap height and stroke matched to the text).
    static var kindGlyphSize: CGFloat { .iconRowSize(forLabelPointSize: titleFont.pointSize) }
    /// A leading pin's glyph square (a pinned workspace row's, a pinned group header's): Home's glyph square,
    /// `kindGlyphSize`, so the pin draws in the box Home's house draws in and centers on the same line under it
    /// (https://github.com/manaflow-ai/cmux/issues/38061: at `leadingGlyphSide`, 4 pt smaller, its ink was 9 pt across
    /// under the house's 14.5).
    static var pinGlyphSide: CGFloat { kindGlyphSize }
    /// The Debug `sidebar.pinnedRowLeading` look: a pinned row with its own icon or dot draws it in the pin's place.
    static var pinnedRowLeadsWithOwnIcon: Bool { SidebarPinnedRowLeading.tunable.value == .ownIcon }
    /// A workspace or group icon's glyph square: the leading icon column it sits in, so the icon follows the sidebar
    /// density (16 compact, 20 comfortable, wider with the text size) instead of one size at every density. Leo
    /// 2026-11-03: "generally we can have stuff more dynamically sized for compact/etc rn i think it's just a one size
    /// for these workspace icons". Compact keeps its old 16 pt glyph exactly.
    static var workspaceGlyphSide: CGFloat { iconColumnBox }
    /// How much a workspace icon's drawing grows with `workspaceGlyphSide`: 1 at compact.
    static var workspaceGlyphScale: CGFloat { workspaceGlyphSide / (Metrics.densityToken("sidebarIconColumn") ?? iconBox) }
    /// A workspace icon's symbol point size: the title's, grown with its glyph square.
    static var workspaceSymbolPointSize: CGFloat { (titleFont.pointSize * workspaceGlyphScale).rounded() }
    /// A workspace icon's favicon side: the row glyph's, grown with its glyph square.
    static var workspaceFaviconSide: CGFloat { (kindGlyphSize * workspaceGlyphScale).rounded() }
    /// The one optical size of every row's leading glyph ink (``SidebarOpticalGlyph``): a favicon, an app icon, the GitHub
    /// mark, a symbol, Home's house and a pin all fill this square along their larger side, at every density (Lawrence
    /// 2026-11-09, 6:55 PM: "the cmux app icon looks smaller ... GitHub logo and the globe are different sizes"). It
    /// starts on the icon column's edge and fits in it (1 to 2 pt narrower); every leading glyph, a pinned
    /// group's pin too, centers in this square, not in the column. Its default
    /// (``SidebarRowTuning/glyphSize``) is a tab's icon box, `Metrics.iconSize`, grown with the sidebar's own density and
    /// text size as ``workspaceFaviconSide`` grows from the sidebar's defaults (Lucas 2026-11-13).
    static var rowGlyphOpticalSide: CGFloat { SidebarRowTuning.glyphSize.value }
    /// The raster box grows with the sidebar settings; measured ink uses the shared optical size.
    /// A tuned glyph size (`sidebarRows.glyphSize`) wins over the box: the glyphs fill the tuned side at every density.
    static var rowGlyphOptics: SidebarOpticalGlyph {
        let tabBox = SidebarRowTuning.glyphSize.tunable.override != nil ? nil
            : Metrics.densityToken("sidebarIconColumn").map { _ in iconColumnBox }
        return SidebarOpticalGlyph(target: rowGlyphOpticalSide, box: tabBox)
    }
    /// The width Home's house draws at the rows' optical glyph size (``rowGlyphOptics``): its ink is fitted by its height,
    /// so it is wider than the square. The rows sit so this house centers under the red traffic light
    /// (``SidebarRowTuning/outerInset``), which every row frame reads, so it is one multiply.
    @MainActor static var homeGlyphInkWidth: CGFloat { rowGlyphOpticalSide * homeGlyphWidthRatio }
    /// The house's ink width over the extent the optical fit holds to the glyph size, measured once: the house's drawing
    /// does not change while the app runs (the icon pack's overlay is fixed at launch, `IconPack.overlaid`).
    @MainActor private static let homeGlyphWidthRatio: CGFloat = {
        let probe = NSImage.icon(IconName.home, size: 32)  // Home's house (SidebarBuiltIn.home.icon)
        guard let ink = SidebarGlyphInk.shared.box(of: probe, glyph: "sidebar.homeProbe"),
              SidebarOpticalGlyph.fittedExtent(ink.size) > 0 else { return 1 }
        return ink.width / SidebarOpticalGlyph.fittedExtent(ink.size)
    }()
    /// Reserve the icon column only when a visible icon precedes the title.
    static func titleTextX(leading: CGFloat, iconSide: CGFloat, swatch: Bool = false) -> CGFloat {
        columns(rowWidth: 0, leadingOffset: leading - titleLeading).text(hasLeadingMark: iconSide > 0)
    }
    /// Workspace title geometry shared by realized rows and virtualized parents of tab rows. A left-rail row with no
    /// symbol, emoji or favicon takes no slot: its bar sits in the leading inset, so its title starts on the one left
    /// edge (Lawrence 2026-11-09, "red dot on left feels weird"; it kept the swatch's slot after #25705).
    /// `reservesIconSlot`: a leading status mark (`sidebar.workspaceRow.statusPlacement` `leading`) keeps the slot.
    static func workspaceTitleX(icon: WorkspaceIcon?, treeDepth: Int, reservesIconSlot: Bool = false) -> CGFloat {
        columns(rowWidth: 0, depth: treeDepth).text(hasLeadingMark: icon != nil || reservesIconSlot || textOnlyKeepsIconSlot)
            - WorkspaceRowView.labelInset
    }
    static func titleXAfterLeadingMark(_ x: CGFloat) -> CGFloat {
        x + WorkspaceRowView.labelInset + indicatorSize + Metrics.space1
    }
    static func leadingTextX(leading: CGFloat) -> CGFloat { columns(rowWidth: 0, leadingOffset: leading - titleLeading).text }
    /// An item's glyph on its `iconBox` well (the list look), clear of the well's edge.
    static var wellGlyphSize: CGFloat { Swift.max(.iconFloor, iconBox - Metrics.space2) }
    /// The Default row's 20 pt square on its 30 pt fill, scaled with the row and sidebar text.
    static var controlSize: CGFloat { Metrics.chromeRowHeight * 2 / 3 }
    /// The +'s side: the top row's one button size, the toolbar band's too (`TopRowSpacing`).
    static var toolbarButtonSize: CGFloat { TopRowSpacing.buttonSide }
    /// The width of the +'s menu segment (the workspace chooser chevron): a narrow indicator
    /// joined to the + as one split button, not a third square button beside Back and Forward.
    static var toolbarMenuSegmentWidth: CGFloat { (toolbarButtonSize * 0.55).rounded() }
    /// The chooser chevron's glyph size: smaller than the +, as a menu indicator, at the +'s weight.
    static var toolbarMenuChevronPointSize: CGFloat { (Metrics.toolbarSymbolPointSize * 0.75).rounded() }
    static var indicatorSize: CGFloat { Metrics.statusMarkSize }
    /// A workspace row's status mark (the shared indicator, or the agent mark in its place): as
    /// tall as the unread badge beside it (Leo 2026-10-13); both read `Metrics.statusMarkSize`.
    static var statusGlyphSize: CGFloat { badgeHeight }
    /// Every status mark that is not a dot or a spinner (the red warning, the yellow needs-you marks) draws in this
    /// box, in every row kind: a workspace row's badge (`RowBadgeView`) and a group header's roll-up alike. Leo
    /// 2026-11-01: "a bigger red warn symbol", like ChatGPT; Leo 2026-11-03: "symbol size discrepancy groups vs
    /// workspaces" (a header drew its warning in the 10 pt indicator box while the rows under it drew 14 pt).
    static let statusMarkSide: CGFloat = 14
    /// A working or loading spinner, in every row kind: the status glyph size, smaller than the warning so it
    /// never outweighs the 8 pt unread dot (Leo 2026-11-03: "i think the spinners are maybe a bit too big").
    static var statusSpinnerSide: CGFloat { statusGlyphSize }
    /// The box a row's status `state` draws in, whatever the row kind: the spinner's for work in flight, the
    /// warning's otherwise. A dot paints `statusDotSize` centered in whichever box it gets.
    static func statusMarkSide(for state: StatusIndicatorState) -> CGFloat {
        state.isWorking || state.isLoading ? statusSpinnerSide : statusMarkSide
    }
    /// A color swatch or machine dot (not a status): 6 pt at compact.
    static var dotSize: CGFloat { Metrics.space3 }
    /// Every status dot's diameter: blue unread, yellow needs attention and any other status dot, in every
    /// row kind (Home and band items, pinned, workspace and nested rows, group header roll-ups, icon and
    /// tile corners, Priority rows). 8 pt at compact, as Claude's and ChatGPT's unread dot (Leo 2026-10-31:
    /// "INCREASE THE SIZE OF THESE BLUE DOTS ON THE SIDEBAR"). Lawrence msg 19696 ("dots are different
    /// size now which is very bad"): the blue dot grew and the orange one did not, so every dot path reads
    /// this one token (`StatusIndicatorView.dotDiameter` for the indicator's dots); no view sizes its own.
    static var statusDotSize: CGFloat { SidebarRowTuning.statusDot.value }
    /// A window rail button's glyph box and glyph (the Codex rail's 15pt
    /// glyphs on 32pt tiles), and its tile's rounding.
    static var railIconBox: CGFloat { Metrics.iconSize + Metrics.space3 }
    static var railGlyphSize: CGFloat { Metrics.iconSize + 1 }
    static var railTileCornerRadius: CGFloat { Metrics.surfaceCornerRadius }
    /// The glyph well of a large sidebar-top tile (the tiles arrangement).
    static var favoriteWell: CGFloat { SidebarDensityTokens.rowHeight + Metrics.space1 }
    /// The glyph in that well: a rail button's glyph grown by the row's density and text size step
    /// (``SidebarRowTokens/extraHeight``), as the well itself grows, so the tile keeps its proportions at every density.
    static var favoriteGlyphSize: CGFloat { railGlyphSize + SidebarRowTokens.current.extraHeight }
    /// As tall as the status glyph beside it (`Metrics.statusMarkSize`).
    static var badgeHeight: CGFloat { Metrics.statusMarkSize }
    static var searchHeight: CGFloat { SidebarRowTokens.current.band.rowHeight }
    /// The profile control's circle at compact density (the icon box, 16 pt). The avatar lives in
    /// the row-height square, so its click target scales with the display density. #23757 grew it
    /// to the square but a hairline (22 pt); Lawrence 2026-10-21 reverted that: "bottom footer
    /// thing too big, revert to old icon sizes".
    static var avatarDiameter: CGFloat { iconBox }
    /// The account/footer row: one plain row tall (24 pt compact, 32 comfortable). It was the subtitle row
    /// less space2 (28/38 pt); Lawrence 2026-11-23: "height of this area is too tall".
    static var footerHeight: CGFloat { Metrics.sidebarRowHeight }
    /// The margin under everything the sidebar draws: the 4 pt grid step (space2 at compact). It was
    /// space4 (8 pt) since Leo 2026-10-20. Lawrence 2026-10-27 (message 13901): the footer is still too
    /// tall, so the margin is cut.
    static var bottomInset: CGFloat { Metrics.space2 }
    static var autoscrollZone: CGFloat { Metrics.sidebarRowHeight }
    /// Rows realized past each edge of the visible list. A scroll draws rows as they come in
    /// (one or two a frame), so a deep overscan bought nothing and cost every frame: each realized
    /// or parked row view is a subtree AppKit walks per scroll frame (tracking areas, layout,
    /// display), 10 rows a side made a scroll cost grow with the workspace count
    /// (sidebar-scroll-perf-DESIGN.md).
    static var overscan: CGFloat { Metrics.sidebarRowHeightWithSubtitle * 3 }
    /// Extra distance past the realization rect before a row view is parked, so a row at the
    /// edge does not park and come back on every small scroll.
    static var pruneMargin: CGFloat { Metrics.sidebarRowHeightWithSubtitle }

    /// Workspace titles: regular weight, read or unread, selected or not
    /// (Lawrence 2026-10-14: "sidebar text should not be bold by default"),
    /// and every title in the primary text color ("All titles primary"):
    /// unread shows by the badge, selection by the fill.
    static var titleFont: NSFont {
        tuned(derivedTitleFont, size: SidebarRowTuning.titleSize.tunable.override, weight: SidebarRowTuning.titleWeight)
    }
    /// ``titleFont`` before the Sidebar Row Tuner (`sidebarRows.titleSize`'s default).
    static var derivedTitleFont: NSFont { sized(rowTitleBase, weight: .regular) }
    /// `base`, or the system face at a tuned size or weight when the tuner sets either.
    private static func tuned(_ base: NSFont, size: CGFloat?, weight: Tunable<SidebarTunedWeight>) -> NSFont {
        let tunedWeight = weight.override
        guard size != nil || tunedWeight != nil else { return base }
        return Typography.system(.default, size: size ?? base.pointSize, weight: (tunedWeight ?? .regular).font)
    }
    /// The theme's sidebar title ink at the tuner's title opacity (`sidebarRows.titleOpacity`). Call inside the
    /// view's theme scope.
    static var titleInk: NSColor {
        let opacity = SidebarRowTuning.titleOpacity.value
        return opacity >= 1 ? Palette.sidebarTitle : Palette.sidebarTitle.withAlphaComponent(Palette.sidebarTitle.alphaComponent * opacity)
    }
    /// How strong every leading glyph draws (`sidebarRows.glyphOpacity`): 1 unless tuned.
    static var glyphOpacity: CGFloat { CGFloat(SidebarRowTuning.glyphOpacity.value) }
    /// Length of the fade that ends a clipped row title (no ellipsis): 24 pt at Compact. At
    /// 16 pt the fade ended at a word gap and read as a hard cut.
    static var titleFadeWidth: CGFloat { Metrics.space6 + Metrics.space4 }
    /// A workspace title at a weight of its own (a row decoration's `weight`), at the title's size.
    static func titleFont(weight: NSFont.Weight) -> NSFont {
        Typography.system(.default, size: titleFont.pointSize, weight: weight)
    }
    static var subtitleFont: NSFont { sized(Typography.caption, weight: .regular) }
    /// One detail line under a row's title (the folder, branch or agent line), as its label lays it out.
    static var detailLineHeight: CGFloat {
        let font = subtitleFont
        if let detailLine, detailLine.font == font { return detailLine.height }
        let height = ceil(NSLayoutManager().defaultLineHeight(for: font))
        detailLine = (font, height)
        return height
    }
    /// `detailLineHeight` for the last caption font: every row layout and render state reads it.
    private static var detailLine: (font: NSFont, height: CGFloat)?
    /// Section headers start on lead; content rows keep their text column without an icon.
    static var titleLeading: CGFloat { columns(rowWidth: 0).lead }
    /// The size a group header's name, glyphs, buttons and corner scale from: 26 of a 32 pt row,
    /// scaled with the row height. The colored bar itself fills the row, as tall as a workspace
    /// row (Lawrence 2026-10-19: "the height of the group headers is identical to the height of
    /// each workspace").
    static func groupHeaderContentHeight(rowHeight: CGFloat) -> CGFloat { rowHeight - 2 * (rowHeight * 0.09).rounded() }
    /// The header's name: its rows' own face, size and regular weight (`titleFont`, which follows `sidebar.textSize`);
    /// the bar's color sets the group apart, not a heavier face (Lawrence 2026-11-05: "group fonts should not be bold").
    /// It was 11 pt medium in the bare system face on the compact bar, smaller than the rows under it (Leo 2026-11-05:
    /// "this strange font of the group on the side ... it just looks sad").
    /// `barHeight` is kept for callers; the name no longer scales with the bar.
    static func groupHeaderFont(barHeight _: CGFloat) -> NSFont {
        Typography.system(.default, size: titleFont.pointSize, weight: TypeScale.regular)
    }
    /// The opt-in member count after a group's name (Lawrence 2026-10-20): a detail, not a title,
    /// so smaller than `name`, at the regular weight, in the tertiary ink (``TextInk``).
    static func groupHeaderCountFont(name: NSFont) -> NSFont {
        Typography.system(.default, size: max(TypeScale.caption, name.pointSize - 2), weight: TypeScale.regular)
    }
    /// The sidebar's text inks on its own background (Leo 2026-10-27, "5 different font colors in sidebar (opacity?)"):
    /// three steps and no per-label opacity. `title` is a row's name (workspace, item, folder group), `secondary` a
    /// header or a control's words, `tertiary` every detail, count and archived name. Text on a group's colored fill
    /// takes that fill's readable ink instead (`GroupHeaderRowView.paintBand`). Call inside the view's theme scope.
    enum TextInk: CaseIterable {
        case title, secondary, tertiary

        var color: NSColor {
            switch self {
            case .title: SidebarStyle.titleInk
            case .secondary: Palette.textSecondary
            case .tertiary: Palette.textTertiary
            }
        }
    }
    /// A name's ink: an archived one drops to the tertiary step, or its own ink dimmed (``archivedNameInk(own:tertiary:)``).
    static func nameInk(_ ink: TextInk, archived: Bool) -> NSColor { archived ? archivedNameInk(own: ink.color, tertiary: TextInk.tertiary.color) : ink.color }
    /// An archived row's icon and group bar (its text takes ``TextInk/tertiary``) (plans/cmux-next/archiving-DESIGN.md): dimmed, still legible.
    static let archivedAlpha: CGFloat = 0.45
    /// The connected-shape prototype applies only to band headers; quiet looks keep their geometry.
    static var groupChromeShape: Bool { SidebarTunables.groupChromeShapeOn && SidebarGroupHeaderStyle.tunable.value == .band }
    /// The members' line: 2 pt normally, 4 pt in the connected-shape prototype.
    static var groupBarWidth: CGFloat { groupChromeShape ? Metrics.space2 : Metrics.space1 }
    static var groupBarX: CGFloat { (Metrics.sidebarRowHeight * 0.12).rounded() }
    /// One nesting step: a nested group's rows move in this far per level below the top.
    static var groupGutter: CGFloat { Metrics.densityToken("sidebarGroupIndent") ?? groupBarX + 2 * Metrics.space1 }
    /// One nesting step in the plain-folder look (`SidebarGroupBackgroundStyle.indentsMembers`): an iconless member's
    /// title starts on its folder name's column, as in a file list (Chief 2026-11-21, "align members under the name").
    /// The folder's name starts on the text column after its glyph (`SidebarColumns.text`); an iconless workspace title
    /// starts on the row's lead (`workspaceTitleX` less `labelInset`, which the title's frame adds back), so the step
    /// is the icon column and its gap.
    static var folderMemberStep: CGFloat {
        let columns = columns(rowWidth: 0)
        return columns.text - columns.lead
    }
    /// How far a row at group level `depth` (`SidebarRow.depth`) moves in from the list's inset.
    /// A top-level group's header and members line up with ungrouped rows: same leading x, same
    /// pill width (Leo 2026-10-21: "THE STUPID INDENT, IS THAT CHROME???? WHY IS THERE INDENT ON
    /// THIS INDENT"). Only a nested group's rows step in, one gutter per level below the first.
    static func groupOffset(depth: Int) -> CGFloat { SidebarIndent(step: groupGutter).offset(level: depth, width: .greatestFiniteMagnitude) }
    /// The members' line sits just left of their rows, in the list's leading inset for a
    /// top-level group, so no hover or selection fill covers it (cx-q5jw) and the rows keep
    /// the ungrouped rows' left edge.
    static func groupLineX(membersMinX: CGFloat) -> CGFloat { max(0, membersMinX - groupRailReach) }
    /// A group header bar's left edge over members at `membersMinX`: the rail's x less the line layout's overhang,
    /// never past the list's edge padding nor right of the members (`SidebarListView.railReach(for:)`). `inside` uses
    /// Chrome's corner geometry all the way to the list edge: the general header padding would clamp that overhang and
    /// put the line back under a member row.
    static func groupBarX(membersMinX: CGFloat) -> CGFloat {
        let edgePadding = groupLineLayout == .inside ? 0 : groupEdgePadding
        return min(membersMinX, max(max(0, groupLineX(membersMinX: membersMinX) - groupHeaderOverhang), edgePadding))
    }
    /// How far left of its members' x a group's rail starts: its width and the gap to the rows. A group
    /// header's bar reaches left by the same amount, so the rail's left edge is the bar's left edge at
    /// every level and density (Lawrence 2026-10-23: "the bar, left side, should be aligned with the
    /// header part left side"), while the header's name keeps the rows' text column.
    static var groupRailReach: CGFloat { Metrics.space1 + groupBarWidth }
    /// How far right of its header bar's left edge an `edge` rail sits: half the gap between the rail and its members,
    /// so the rail is centred in its lane, with the same room on each side (Lawrence 2026-11-17: "have slight padding
    /// on left as well"). The other half stays between the rail and its members' fills. Only under the band, whose
    /// header is a pane with its own left edge; the quieter looks keep the rail on their leading dot.
    static var groupRailInset: CGFloat {
        SidebarGroupHeaderStyle.tunable.value == .band ? (groupRailReach - groupBarWidth) / 2 : 0
    }
    /// The least room a group header's bar and rail keep from the list's left edge (Lawrence 2026-10-25: "groups
    /// headers and rails need more left padding"): they sat flush at 0 and 2 pt. The rows' inset less the rail and
    /// its gap (`groupRailReach`; 2 pt compact, 4 pt comfortable), so the padding never eats the rail's gap: at
    /// `horizontalInset - groupBarWidth` the rail sat flush against its members' fills (Lawrence 2026-10-30, "alignment
    /// here is bad").
    static var groupEdgePadding: CGFloat { max(0, horizontalInset - groupRailReach) }
    /// The cut between a header's bar and its members' line: Chrome's (Leo 2026-10-19: "chrome has a neat little
    /// cut line"). A `joined` line has none.
    static var groupLineCut: CGFloat { Metrics.space3 }
    /// The Debug `sidebar.groupLineLayout` choice.
    static var groupLineLayout: SidebarGroupLineLayout { groupChromeShape ? .joined : SidebarGroupLineLayout.tunable.value }
    /// How far inside a header's left edge Chrome sets its line (Leo 2026-10-19: about 4 to 5 pt): the line's right
    /// edge meets the end of the app's item corner arc (the row fill's own corner is rounder since 2026-11-02).
    static var groupLineCornerInset: CGFloat { max(0, Metrics.itemCornerRadius - groupBarWidth) }
    /// How much further left than its rail a group header's bar reaches: `inside`, the corner inset, so the line sits
    /// under the bar's rounded corner (never past the list's edge, `SidebarListView.railReach(for:)`).
    static var groupHeaderOverhang: CGFloat { groupLineLayout == .inside ? groupLineCornerInset : 0 }
    /// The quiet group headers' color dot, in the header's leading corner (cx-25az).
    static var groupDotSize: CGFloat { max(6, (Metrics.sidebarRowHeight * 0.28).rounded()) }
    /// A section or list header ("Pinned", "Projects", "Recents", a computer's name): the Codex sidebar's quiet
    /// heading (https://github.com/manaflow-ai/cmux/issues/39956), the rows' own size at the regular weight in the
    /// secondary ink, not a smaller semibold label. The Codex heading measures 13 px over 13 px rows, about 59% of
    /// the way from its ground to white, which `textSecondary` (62%) matches.
    static var headerFont: NSFont {
        tuned(derivedHeaderFont, size: SidebarRowTuning.headingSize.tunable.override ?? Metrics.densityToken("sidebarHeadingSize"),
              weight: SidebarRowTuning.headingWeight)
    }
    /// ``headerFont`` before the Sidebar Row Tuner (`sidebarRows.headingSize`'s default).
    static var derivedHeaderFont: NSFont { sized(rowTitleBase, weight: .regular) }
    /// A row title's base font: the density's own `sidebarTitleSize` (its tab's title, Lucas 2026-11-14) where it sets one,
    /// else the body text as before (Compact and Ultra-compact keep their grid's sizes).
    private static var rowTitleBase: NSFont {
        Metrics.densityToken("sidebarTitleSize") != nil ? Typography.sidebarTitle : Typography.body
    }
    /// The count: tabular digits in the system face (a monospaced face read
    /// boxy and cramped, Leo 2026-10-13), at the shortcut size.
    static var badgeFont: NSFont { Typography.system(.monospacedDigit, size: Typography.shortcut.pointSize, weight: .medium) }
    /// How far an AppKit label cell draws its text inside its frame: a label
    /// sits this much before the edge its text aligns to.
    static var labelCellPadding: CGFloat { LayoutGrid.halfStep }
    /// A user-chosen SF Symbol at the title's point size, where symbols match the text beside them.
    static var glyphConfig: NSImage.SymbolConfiguration { .init(pointSize: workspaceSymbolPointSize, weight: .regular) }
    /// A header's disclosure chevron, filling its `Metrics.smallIconSize` box.
    static func chevron(collapsed: Bool) -> NSImage {
        NSImage.icon(collapsed ? .disclosureCollapsed : .disclosureExpanded, size: Metrics.smallIconSize)
    }

    /// A user color from the group palette, shared with tab groups (`GroupColor.markColor`).
    static func color(_ color: GroupColor) -> NSColor {
        color.markColor
    }

}
