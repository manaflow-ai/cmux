#if os(iOS)
@preconcurrency import CmuxMetalListCore
import CmuxMobileDesign
import CmuxMobileModel
import CoreText
import SwiftUI
import UIKit

/// The phone's look for the Metal Workspaces list: each item drawn as today's SwiftUI cell draws it, from the
/// same theme tokens (`CmuxMobileTheme`), Dynamic Type text styles and metrics (`CmuxMobileListColumn`, the cell
/// margins of `WorkspacesListController.margins`), in light and dark. Thread safe: the engine lays rows out on a
/// background queue, so colours are resolved once on the main thread and fonts are made per text size under a lock.
final class WorkspacesMetalPresenter: ListRowPresenter, @unchecked Sendable {
    /// Resolved theme colours for one appearance.
    struct Palette {
        var bg, label, label2, label3, fillSelected, fillPressed, warning, separator, tint: ListColor
        /// CmuxSpinner's ink when its host gives none (`UIColor.secondaryLabel`): the working mark's dots.
        var spinner: ListColor
        /// A group header's press wash: `.cmuxPressFill`'s own (`UIColor.cmuxMobileFillPressed`, black at 0.13 on the
        /// light page). The theme's `fillPressed` is the same colour today; this follows the button style if they part.
        /// (The 236 the fold clip read under the Metal header at 08fbbd85 was a fill already half faded, not a colour:
        /// `WorkspacesMetalController+Press.swift`.)
        var buttonPressed: ListColor
    }

    /// The fonts and the scaled metrics of one Dynamic Type size.
    struct Typography {
        var body, bodySemibold, footnote, footnoteSemibold, footnoteDigits, subheadline, subheadlineSemibold: UIFont
        /// The status gutter (32 pt at Large), the Needs You disc (10) and the done disc (8).
        var gutter, needsYouDisc, doneDisc: CGFloat
        var isAccessibility: Bool
    }

    private let palettes: [Int: Palette]
    private let lock = NSLock()
    private var types: [String: Typography] = [:]
    private var symbolSizes: [ListSymbol: (size: CGSize, baseline: CGFloat)] = [:]
    /// Group headers drawn as the drop's target while a drag hovers inside their group (`emphasize`).
    private var emphasized: Set<String> = []

    /// The selection highlight's fill for a context menu's preview (`highlight(.selection)`): rows draw their own.
    var drawsOwnSelection = true
    /// The host turns a working row's spinner and shimmer itself (`WorkspacesMetalAnimations`): the row draws an
    /// invisible mark tagged `spinnerTag` where the dots go, names its shimmering line `shimmerName`, and draws
    /// nothing timed. Set before the first layout.
    var hostsSpinners = false
    /// What VoiceOver reads of a `pending` row (a workspace row away from the screen, not converted yet), by its id:
    /// the host converts its words when VoiceOver asks (`WorkspacesMetalController.spokenContent`). A pending row read as
    /// nothing, so only the rows converted at the mount were VoiceOver elements (118 of 200), where every cell of the
    /// UICollectionView list is reachable. VoiceOver asks on the main thread.
    var pendingSpoken: (@MainActor (String) -> WorkspacesMetalContent?)?
    static var spinnerTag: ListTag { "spinner" }
    /// The lifted row's corner, the UIKit list's drag preview's (`UIBezierPath(roundedRect:cornerRadius: 12)`).
    static let liftCorner: CGFloat = 12
    static var shimmerName: String { "shimmer" }

    @MainActor init() {
        var palettes: [Int: Palette] = [:]
        let theme = CmuxMobileTheme.standard
        for dark in [false, true] {
            for contrast in [false, true] {
                let traits = UITraitCollection { traits in
                    traits.userInterfaceStyle = dark ? .dark : .light
                    traits.accessibilityContrast = contrast ? .high : .normal
                }
                func color(_ token: CmuxMobileColorToken) -> ListColor { ListColor(cgColor: token.uiColor.resolvedColor(with: traits).cgColor) }
                func color(_ ui: UIColor) -> ListColor { ListColor(cgColor: ui.resolvedColor(with: traits).cgColor) }
                palettes[Self.paletteKey(dark: dark, contrast: contrast)] = Palette(
                    bg: color(theme.colors.bg), label: color(theme.colors.label), label2: color(theme.colors.label2),
                    label3: color(theme.colors.label3), fillSelected: color(theme.colors.fillSelected),
                    fillPressed: color(theme.colors.fillPressed), warning: color(theme.colors.warning),
                    separator: color(UIColor.separator), tint: color(UIColor.tintColor), spinner: color(UIColor.secondaryLabel),
                    buttonPressed: color(UIColor.cmuxMobileFillPressed))
            }
        }
        self.palettes = palettes
    }

    private static func paletteKey(dark: Bool, contrast: Bool) -> Int { (dark ? 2 : 0) + (contrast ? 1 : 0) }

    func palette(_ appearance: ListAppearance) -> Palette {
        palettes[Self.paletteKey(dark: appearance.isDark, contrast: appearance.increasedContrast)]!
    }

    /// The fonts and metrics at a content size category (`ListAppearance.contentSizeCategory`).
    func type(_ category: String) -> Typography {
        lock.lock()
        defer { lock.unlock() }
        if let known = types[category] { return known }
        let size = UIContentSizeCategory(rawValue: category.isEmpty ? UIContentSizeCategory.large.rawValue : category)
        let traits = UITraitCollection(preferredContentSizeCategory: size)
        func font(_ style: UIFont.TextStyle) -> UIFont { UIFont.preferredFont(forTextStyle: style, compatibleWith: traits) }
        let body = font(.body), footnote = font(.footnote), subheadline = font(.subheadline)
        let dynamic = DynamicTypeSize(size) ?? .large
        let made = Typography(
            body: body, bodySemibold: .systemFont(ofSize: body.pointSize, weight: .semibold),
            footnote: footnote, footnoteSemibold: .systemFont(ofSize: footnote.pointSize, weight: .semibold),
            footnoteDigits: .monospacedDigitSystemFont(ofSize: footnote.pointSize, weight: .regular),
            subheadline: subheadline, subheadlineSemibold: .systemFont(ofSize: subheadline.pointSize, weight: .semibold),
            gutter: CmuxMobileListColumn.scaled(CmuxMobileListColumn.plainGutter, dynamic),
            needsYouDisc: CmuxMobileListColumn.scaled(10, dynamic), doneDisc: CmuxMobileListColumn.scaled(8, dynamic),
            isAccessibility: size.isAccessibilityCategory)
        types[category] = made
        return made
    }

    /// An SF Symbol's drawn size and its baseline above its bottom (how a SwiftUI `Image` sits on a text baseline).
    /// A no-break space's advance in `font`: what joins an inline icon to the name at accessibility sizes.
    nonisolated static func noBreakSpace(_ font: UIFont) -> CGFloat {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "\u{00A0}", attributes: [.font: font]))
        return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    }

    func symbolMetrics(_ symbol: ListSymbol) -> (size: CGSize, baseline: CGFloat) {
        lock.lock()
        if let known = symbolSizes[symbol] { lock.unlock(); return known }
        lock.unlock()
        let weight: UIImage.SymbolWeight = symbol.weight >= 0.27 ? .semibold : .regular
        let configuration = UIImage.SymbolConfiguration(pointSize: symbol.pointSize, weight: weight)
        let image = UIImage(systemName: symbol.name, withConfiguration: configuration)
        let metrics = (size: image?.size ?? CGSize(width: symbol.pointSize, height: symbol.pointSize),
                       baseline: image?.baselineOffsetFromBottom ?? 0)
        lock.lock()
        symbolSizes[symbol] = metrics
        lock.unlock()
        return metrics
    }

    /// Whether `headerID` draws as the drop's target; returns whether that changed (the host lays it out again).
    @discardableResult
    func emphasize(_ headerIDs: Set<String>) -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        let changed = emphasized.symmetricDifference(headerIDs)
        emphasized = headerIDs
        return changed
    }

    private func isEmphasized(_ id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return emphasized.contains(id)
    }

    // MARK: ListRowPresenter

    var layoutIsThreadSafe: Bool { true }

    func estimatedHeight(for row: ListRow, context: ListLayoutContext) -> CGFloat {
        guard let content = row.content(as: WorkspacesMetalContent.self) else { return 44 }
        let type = type(context.appearance.contentSizeCategory)
        let spacing = CGFloat(content.spacingAbove)
        switch content.body {
        case let .row(row):
            return spacing + Self.estimatedRowHeight(type, showsLine: row.showsLine, scale: context.scale)
        case let .pending(showsLine):
            return spacing + Self.estimatedRowHeight(type, showsLine: showsLine, scale: context.scale)
        case .title: return spacing + 14 + Self.textHeight(type.footnote, scale: context.scale) + 2
        case .group: return spacing + 4 + 10 + Self.textHeight(type.footnote, scale: context.scale) + 4
        case .folder: return spacing + 10 + 6 + Self.textHeight(type.footnote, scale: context.scale) + 2
        case let .hosted(height, estimate): return spacing + CGFloat(height ?? estimate)
        }
    }

    func layout(_ row: ListRow, into builder: inout ListDisplayBuilder) -> CGFloat {
        guard let content = row.content(as: WorkspacesMetalContent.self) else { return 0 }
        let context = builder.context
        let type = type(context.appearance.contentSizeCategory)
        let palette = palette(context.appearance)
        let top = CGFloat(content.spacingAbove)
        switch content.body {
        case let .row(model):
            return top + layoutRow(model, top: top, type: type, palette: palette, builder: &builder)
        case let .title(title):
            // `SectionTitle`: footnote semibold in label2 at the text column, cell margins 14 / 2.
            let line = builder.line(title, font: type.footnoteSemibold, maxWidth: max(0, context.width - 20 - type.gutter))
            builder.text(line, at: CGPoint(x: type.gutter, y: top + 14 + type.footnoteSemibold.ascender), color: palette.label2)
            return top + 14 + Self.textHeight(type.footnote, scale: context.scale) + 2
        case let .group(group):
            return top + layoutGroup(group, id: row.id, top: top, type: type, palette: palette, builder: &builder)
        case let .folder(name, count):
            return top + layoutFolder(name: name, count: count, top: top, type: type, palette: palette, builder: &builder)
        case let .hosted(height, estimate):
            return top + CGFloat(height ?? estimate)
        case let .pending(showsLine):
            // Never drawn: the controller converts a row before it comes near the screen. Its room, if it were.
            return top + Self.estimatedRowHeight(type, showsLine: showsLine, scale: context.scale)
        }
    }

    /// A workspace row's height before it is laid out (a converted row's and a `pending` row's alike).
    static func estimatedRowHeight(_ type: Typography, showsLine: Bool, scale: CGFloat) -> CGFloat {
        if type.isAccessibility {
            return 20 + textHeight(type.body, lines: 2, scale: scale)
                + (showsLine ? 3 + textHeight(type.subheadline, lines: 2, scale: scale) : 0)
        }
        return rowHeight(type, showsLine: showsLine, scale: scale)
    }

    /// A group header's button inside its row: its top below the row's, its trailing edge short of the row's.
    nonisolated static let groupButtonInsetTop: Double = 4
    nonisolated static let groupButtonInsetTrailing: Double = 20

    func accessibility(for row: ListRow) -> ListRowAccessibility {
        guard var content = row.content(as: WorkspacesMetalContent.self) else { return ListRowAccessibility(label: row.id) }
        if case .pending = content.body, Thread.isMainThread, let spoken = pendingSpoken,
           let words = MainActor.assumeIsolated({ spoken(row.id) }) {
            content = words
        }
        var info = ListRowAccessibility(label: content.label, value: content.value, hint: content.hint, actions: content.actions,
                                        isHeading: content.isHeading)
        info.identifier = content.identifier
        // As the UIKit list's headers read: a group header is a button whose value says its state already
        // ("Collapsed, 3 workspaces", "Expanded"; so not expandable here, which would say it twice); a section's title
        // and a folder's header are only headers.
        switch content.body {
        case .title, .folder: info.isButton = false
        case .group:
            // The header's element is its button, the press fill's box (`layoutGroup`): 4 pt below the row's top and
            // 20 pt short of its trailing edge. The UIKit list's read {{0, 713.7}, {382, 29.7}} where the Metal row's
            // read {{0, 709.7}, {402, 33.7}} in the parity run at 5965d27a.
            info.frameInsetTop = Self.groupButtonInsetTop
            info.frameInsetTrailing = Self.groupButtonInsetTrailing
        case .row, .hosted, .pending: break
        }
        return info
    }

    func highlight(_ kind: ListHighlightKind, for row: ListRow, size: CGSize, context: ListLayoutContext) -> ListHighlight? {
        switch kind {
        case .dropTarget:
            // Into a group: the header draws its own tint (`emphasize`, the UIKit list's `showHighlight` as the system's
            // drag shows it), its only one. This undimmed tint at 0.14 drew over it too: the into-group clip at
            // 1c217ff9 read 240,243,246 behind the lifted card where the UIKit list's header read 246,246,246.
            return nil
        case .selection where !drawsOwnSelection:
            return ListHighlight(frame: CGRect(origin: .zero, size: size), fill: palette(context.appearance).fillSelected)
        default:
            return nil
        }
    }

    // MARK: Rows

    /// A SwiftUI `Text`'s height: its lines' height rounded up to the screen's pixels, as SwiftUI sizes a text's frame
    /// (17 pt body: 20.29 → 20.33 at 3x). Unrounded, every row came out a sixth of a point short of the UIKit list's.
    /// `extra`: what an inline icon adds to its line, past the font's ascender and descender.
    /// Each line past the first adds `linePitch`.
    static func textHeight(_ font: UIFont, lines: Int = 1, scale: CGFloat, extra: CGFloat = 0) -> CGFloat {
        let pixels = max(scale, 1)
        let height = font.lineHeight + linePitch(font) * CGFloat(max(1, lines) - 1) + extra
        return ((height * pixels) - 0.001).rounded(.up) / pixels
    }

    /// From one baseline of a wrapped SwiftUI `Text` to the next: the text style's Dynamic Type line height, which a
    /// style's font (`preferredFont(forTextStyle:)`, never a weight of it made by size) carries as its line height
    /// plus its leading (body 17 pt: 22, AX-L 33 pt: 40, AX5 53 pt: 62). With the line height alone a wrapped name's
    /// second line sat 2 px high at AX-L; rounded up, it sat 1-2 pt off at the other sizes
    /// (`WorkspacesMetalLinePitchTests` measures `Text` at each size).
    static func linePitch(_ font: UIFont) -> CGFloat {
        font.lineHeight + font.leading
    }

    /// How far inline pieces reach past a font's line: above its ascender and below its descender. A line holding
    /// them is that much taller (its ascent and descent are its tallest run's).
    static func overhang(of pieces: [(ascent: CGFloat, descent: CGFloat)], font: UIFont) -> (above: CGFloat, below: CGFloat) {
        var above: CGFloat = 0, below: CGFloat = 0
        for piece in pieces {
            above = max(above, piece.ascent - font.ascender)
            below = max(below, piece.descent + font.descender)
        }
        return (above, below)
    }

    /// How far line 2 sits lower when line 1 holds an image taller than the name's line. Below accessibility sizes
    /// the pin and icon are images beside the name (`WorkspaceRow.name`, an `HStack` centring them): line 1 takes
    /// the tallest one's height with the name centred in it, and the cell, whose height is its rule's, centres the
    /// taller content, so the name stays where it was and line 2 moves down half the difference, in whole pixels
    /// (SF's hammer at Large: 5 px on a 3x screen).
    static func lineTwoDrop(images: [CGFloat], line: CGFloat, scale: CGFloat) -> CGFloat {
        let excess = max(0, (images.max() ?? 0) - line)
        let pixels = max(scale, 1)
        return (excess / 2 * pixels).rounded() / pixels
    }

    /// The top of an image beside the name in `WorkspaceRow.name`'s `HStack` (centre alignment): its centre on the name
    /// line's, on a whole pixel as SwiftUI places a view. On the baseline, the sparkles symbol sat 2 px high on a 3x
    /// screen (its baseline offset is not its centre's): the n5000 fling's pixel check at f56475fc, 24 frames.
    static func besideName(_ height: CGFloat, nameTop: CGFloat, nameHeight: CGFloat, scale: CGFloat) -> CGFloat {
        let pixels = max(scale, 1)
        return ((nameTop + (nameHeight - height) / 2) * pixels).rounded() / pixels
    }

    /// A row's height at a non-accessibility size: the cell's 10 pt margins around the name line and line 2
    /// (3 pt apart), at least 40 pt with line 2 and 32 without (`WorkspaceRow`'s `minHeight` frame).
    static func rowHeight(_ type: Typography, showsLine: Bool, scale: CGFloat) -> CGFloat {
        let content = textHeight(type.body, scale: scale) + (showsLine ? 3 + textHeight(type.subheadline, scale: scale) : 0)
        return 20 + max(content, showsLine ? 40 : 32)
    }

    private func layoutRow(_ row: WorkspacesMetalRow, top: CGFloat, type: Typography, palette: Palette,
                           builder: inout ListDisplayBuilder) -> CGFloat {
        let context = builder.context
        let width = context.width
        let trailing = width - 20
        let gutter = type.gutter
        let alpha: CGFloat = row.isStale ? 0.55 : 1
        let glyph = CGFloat(row.glyphOpacity) * alpha
        let titleColor: ListColor = switch row.titleInk {
        case .label: palette.label
        case .label2: palette.label2
        case .label3: palette.label3
        }

        // The pieces before the name: the pin of a workspace pinned in its group, then its icon.
        let pin = row.pinnedInGroup ? ListSymbol(WorkspaceRow.pinInGroupSymbol, pointSize: type.footnote.pointSize) : nil
        var iconSymbol: ListSymbol?
        var iconLine: ListTextLine?
        switch row.icon {
        case let .symbol(name)?: iconSymbol = ListSymbol(name, pointSize: type.body.pointSize)
        case let .emoji(text)?: iconLine = builder.line(text, font: type.body)
        case nil: break
        }
        let time = row.time.map { builder.line($0, font: type.footnoteDigits) }

        // Heights and baselines.
        var nameLines: [ListTextLine] = []
        var timeBelow = false
        var statusLines: [ListTextLine] = []
        // After the pin and after the icon: 5 pt beside the name (an `HStack`). At accessibility sizes they are inline
        // in the name's text (`nameText(holdingIcon:)`, `leadingText`), each joined to what follows by a no-break space
        // in the font that text inherits, SwiftUI's `.body` (the row sets none): 5 pt put AX-L's names 2 pt left.
        let leadGap = type.isAccessibility ? Self.noBreakSpace(type.body) : 5
        var leadWidth: CGFloat = 0
        if let pin { leadWidth += symbolMetrics(pin).size.width + leadGap }
        if let iconSymbol { leadWidth += symbolMetrics(iconSymbol).size.width + leadGap }
        if let iconLine { leadWidth += iconLine.width + leadGap }
        let attributed = statusAttributed(row, type: type, palette: palette)
        if type.isAccessibility {
            // `accessibleNameLine`: the name in up to 2 lines beside its time; else up to 3 across the row, the
            // time under it. Line 2 in up to 2 lines.
            let besideTime = trailing - gutter - (time.map { $0.width + 16 } ?? 0)
            let firstTry = wrap(row.title, font: type.bodySemibold, color: titleColor, widths: [besideTime - leadWidth, besideTime], maxLines: 2, fonts: builder.fonts)
            if firstTry.fits {
                nameLines = firstTry.lines
            } else {
                nameLines = wrap(row.title, font: type.bodySemibold, color: titleColor, widths: [trailing - gutter - leadWidth, trailing - gutter],
                                 maxLines: 3, fonts: builder.fonts).lines
                timeBelow = time != nil
            }
            if let attributed { statusLines = wrapAttributed(attributed, width: trailing - gutter, maxLines: 2, fonts: builder.fonts) }
        } else {
            var maxTitle = trailing - gutter - leadWidth - (time.map { $0.width + 24 } ?? 16)
            maxTitle = max(0, maxTitle)
            nameLines = [builder.line(row.title, font: type.bodySemibold, color: titleColor, maxWidth: maxTitle)]
            if let attributed { statusLines = [ListTextLine.make(attributed, maxWidth: trailing - gutter, truncation: .tail, fonts: builder.fonts)] }
        }
        let scale = context.scale
        let bodyLine = Self.linePitch(type.body)
        // At accessibility sizes the pin and icon are inline in the name's text (`nameText(holdingIcon:)`): a symbol
        // reaching past the title font's line makes line 1 taller (SF's speech bubble at AX-L: 2 pt more, below).
        var inline: [(ascent: CGFloat, descent: CGFloat)] = []
        if type.isAccessibility {
            for symbol in [pin, iconSymbol].compactMap({ $0 }) {
                let metrics = symbolMetrics(symbol)
                inline.append((metrics.size.height - metrics.baseline, metrics.baseline))
            }
            if let iconLine { inline.append((iconLine.ascent, iconLine.descent)) }
        }
        let overhang = Self.overhang(of: inline, font: type.bodySemibold)
        let lineTwoDrop = type.isAccessibility ? 0 : Self.lineTwoDrop(
            images: [pin, iconSymbol].compactMap { $0 }.map { symbolMetrics($0).size.height },
            line: Self.textHeight(type.body, scale: scale), scale: scale)
        let nameTextHeight = Self.textHeight(type.body, lines: nameLines.count, scale: scale, extra: overhang.above + overhang.below)
        let nameHeight = nameTextHeight + (timeBelow ? 3 + Self.textHeight(type.footnote, scale: scale) : 0)
        let statusHeight = statusLines.isEmpty ? 0 : 3 + Self.textHeight(type.subheadline, lines: statusLines.count, scale: scale)
        let contentHeight = nameHeight + statusHeight
        let inner = max(contentHeight, statusLines.isEmpty ? 32 : 40)
        let height = 20 + inner
        // A row held at its minimum height centres its content on a whole pixel, as SwiftUI places a view: half the
        // room in whole pixels, a half rounded down the screen. In points, XS's 17/6 pt (8.5 px) came out 8.4999999 px
        // and sat a pixel high.
        let contentTop = top + 10 + Self.centred(room: inner - contentHeight, scale: scale)
        let baseline = contentTop + type.bodySemibold.ascender + overhang.above

        // The cell's background, then the press or selection fill over the whole cell (`RowPressStyle`).
        // Lifted, the cell as the UIKit list's drag preview shows it: on the page's colour, its corners rounded 12
        // (`dragPreviewParametersForItemAt`). In its slot the corners meet the page and do not show.
        builder.rect(CGRect(x: 0, y: top, width: width, height: height), fill: palette.bg,
                     radius: context.state.contains(.lifted) ? Self.liftCorner : 0, curve: .continuous)
        if context.state.contains(.pressed) || context.state.contains(.selected) {
            builder.rect(CGRect(x: 0, y: top, width: width, height: height), fill: palette.fillSelected, opacity: alpha)
        }

        // The gutter mark, its centre half a Needs You disc over the name's baseline.
        let markY = baseline - type.needsYouDisc / 2
        let markX = gutter / 2
        switch row.mark {
        case .needsYou:
            let d = type.needsYouDisc
            builder.rect(CGRect(x: markX - d / 2, y: markY - d / 2, width: d, height: d), fill: palette.warning, radius: d / 2,
                         opacity: glyph, tag: "mark")
        case .done:
            let d = type.doneDisc
            builder.rect(CGRect(x: markX - d / 2, y: markY - d / 2, width: d, height: d), fill: palette.label, radius: d / 2,
                         opacity: glyph, tag: "mark")
        case .working:
            // `CmuxSpinner(role: .thinking).controlSize(.mini)`: the dots style, 10 pt, moving only while on screen.
            let side: CGFloat = 10
            let box = CGRect(x: markX - side / 2, y: markY - side / 2, width: side, height: side)
            if hostsSpinners {
                builder.rect(box, fill: palette.spinner, opacity: 0, tag: Self.spinnerTag)
            } else {
                builder.dots(in: box, color: palette.spinner, opacity: glyph, tag: "mark")
            }
        case let .color(stored):
            if let swatch = Self.swatch(stored, dark: context.appearance.isDark) {
                let w = type.doneDisc / 2, h = type.doneDisc * 2
                builder.rect(CGRect(x: markX - w / 2, y: markY - h / 2, width: w, height: h), fill: swatch, radius: 2, opacity: glyph, tag: "mark")
            }
        case .none:
            break
        }

        // Line 1: pin, icon, name; the time trailing on the first baseline (or under the name).
        var x = gutter
        // Beside the name (an `HStack` centring them) the pin and icon are centred on its line; inline in its text (at
        // accessibility sizes) they sit on its baseline.
        let nameTop = baseline - type.bodySemibold.ascender - overhang.above
        func imageY(_ metrics: (size: CGSize, baseline: CGFloat)) -> CGFloat {
            type.isAccessibility ? baseline + metrics.baseline - metrics.size.height
                : Self.besideName(metrics.size.height, nameTop: nameTop, nameHeight: Self.textHeight(type.body, scale: scale), scale: scale)
        }
        if let pin {
            let metrics = symbolMetrics(pin)
            builder.symbol(pin, in: CGRect(x: x, y: imageY(metrics), width: metrics.size.width,
                                           height: metrics.size.height), tint: palette.label2, opacity: glyph, tag: "pin")
            x += metrics.size.width + leadGap
        }
        if let iconSymbol {
            let metrics = symbolMetrics(iconSymbol)
            builder.symbol(iconSymbol, in: CGRect(x: x, y: imageY(metrics), width: metrics.size.width,
                                                  height: metrics.size.height), tint: palette.label2, opacity: glyph, tag: "icon")
            x += metrics.size.width + leadGap
        } else if let iconLine {
            builder.text(iconLine, at: CGPoint(x: x, y: baseline), color: palette.label, opacity: glyph, tag: "icon")
            x += iconLine.width + leadGap
        }
        for (index, line) in nameLines.enumerated() {
            builder.text(line, at: CGPoint(x: index == 0 ? x : gutter, y: baseline + (index == 0 ? 0 : bodyLine * CGFloat(index) + overhang.below)), color: titleColor,
                         opacity: alpha, name: index == 0 ? "title" : nil)
        }
        if let time {
            let timeColor = row.timeStrong ? palette.label : palette.label2
            if timeBelow {
                let y = contentTop + nameTextHeight + 3 + type.footnoteDigits.ascender
                builder.text(time, at: CGPoint(x: gutter, y: y), color: timeColor, opacity: glyph, tag: "time")
            } else {
                builder.text(time, at: CGPoint(x: trailing - time.width, y: baseline), color: timeColor, opacity: glyph, tag: "time")
            }
        }

        // Line 2.
        if !statusLines.isEmpty {
            let first = contentTop + nameHeight + 3 + type.subheadline.ascender + lineTwoDrop
            var shimmerBox: CGRect?
            for (index, line) in statusLines.enumerated() {
                let origin = CGPoint(x: gutter, y: first + Self.linePitch(type.subheadline) * CGFloat(index))
                builder.text(line, at: origin, color: palette.label2, opacity: CGFloat(row.lineOpacity) * alpha,
                             tag: index == 0 ? "line" : "line2")
                // `ShimmerText`: the "is working" line in `label`, seen through a band sweeping across it.
                guard row.lineShimmers else { continue }
                if hostsSpinners {
                    // The text's frame as SwiftUI sizes it: its width, or all the room when it was cut.
                    let room = trailing - gutter
                    let box = CGRect(x: gutter, y: origin.y - type.subheadline.ascender,
                                     width: line.width >= room - 0.5 ? room : line.width.rounded(.up), height: type.subheadline.lineHeight)
                    shimmerBox = shimmerBox.map { $0.union(box) } ?? box
                } else {
                    builder.shimmer(line, at: origin, color: palette.label, opacity: CGFloat(row.lineOpacity) * alpha)
                }
            }
            if let shimmerBox { builder.name(Self.shimmerName, frame: shimmerBox) }
        }

        // The hairline from the text column to 16 pt from the trailing edge (`WorkspacesListCell`).
        builder.rect(CGRect(x: gutter, y: top + height - 1, width: max(0, width - gutter - WorkspacesListCell.separatorTrailing), height: 1),
                     fill: palette.separator)
        return height
    }

    /// Line 2 as one attributed run: the lead in the primary ink and semibold, " · ", the rest in label2.
    private func statusAttributed(_ row: WorkspacesMetalRow, type: Typography, palette: Palette) -> NSAttributedString? {
        guard row.showsLine else { return nil }
        let text = NSMutableAttributedString()
        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        if let lead = row.lineLead {
            text.append(NSAttributedString(string: lead, attributes: [fontKey: type.subheadlineSemibold,
                                                                      ListTextLine.colorKey: ListColorBox(palette.label)]))
            if row.lineRest != nil {
                text.append(NSAttributedString(string: " · ", attributes: [fontKey: type.subheadline,
                                                                          ListTextLine.colorKey: ListColorBox(palette.label2)]))
            }
        }
        if let rest = row.lineRest {
            text.append(NSAttributedString(string: rest, attributes: [fontKey: type.subheadline,
                                                                      ListTextLine.colorKey: ListColorBox(palette.label2)]))
        }
        return text
    }

    /// Words wrapped into lines of the given widths (the last width repeats), the last line truncated; `fits`:
    /// every word fits whole on a line (the first in the first width), as `ViewThatFits(in: .horizontal)` judges
    /// `WholeWordsText`: its width is its widest word's, so a name cut after its last line still fits.
    private func wrap(_ string: String, font: UIFont, color: ListColor, widths: [CGFloat], maxLines: Int, fonts: ListFontRegistry)
        -> (lines: [ListTextLine], fits: Bool) {
        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        let attributed = NSAttributedString(string: string, attributes: [fontKey: font, ListTextLine.colorKey: ListColorBox(color)])
        let lines = wrapAttributed(attributed, widths: widths, maxLines: maxLines, fonts: fonts)
        let fits = WorkspaceRow.wrapWords(string).enumerated().allSatisfy { index, word in
            let room = index == 0 ? (widths.first ?? 0) : (widths.last ?? 0)
            return CGFloat(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(NSAttributedString(string: word, attributes: [fontKey: font])), nil, nil, nil))
                <= room
        }
        return (lines, fits)
    }

    private func wrapAttributed(_ attributed: NSAttributedString, width: CGFloat, maxLines: Int, fonts: ListFontRegistry) -> [ListTextLine] {
        wrapAttributed(attributed, widths: [width], maxLines: maxLines, fonts: fonts)
    }

    /// Lines of the given widths (the last repeats), at most `maxLines`, the last truncated. As SwiftUI's `Text`
    /// breaks them (`NSLineBreakStrategy.standard`, its push-out): a paragraph that fits never ends on a lone word
    /// when the line before can give it one ("Metal / workspace badge", not "Metal workspace / badge").
    private func wrapAttributed(_ attributed: NSAttributedString, widths: [CGFloat], maxLines: Int, fonts: ListFontRegistry) -> [ListTextLine] {
        let ranges = Self.lineRanges(attributed, widths: widths, maxLines: maxLines)
        return ranges.enumerated().map { index, range in
            let width = max(1, widths[min(index, widths.count - 1)])
            let trimmed = NSMutableAttributedString(attributedString: attributed.attributedSubstring(from: range))
            while trimmed.string.hasSuffix(" ") { trimmed.deleteCharacters(in: NSRange(location: trimmed.length - 1, length: 1)) }
            return ListTextLine.make(trimmed, maxWidth: width, truncation: .tail, fonts: fonts)
        }
    }

    /// Where `wrapAttributed` breaks: greedy lines, then the push-out of a lone last word, then the lines past
    /// `maxLines` joined into the last (which truncates).
    /// The offset that centres content in `room` points of slack on whole pixels, a half pixel rounded down the screen.
    static func centred(room: CGFloat, scale: CGFloat) -> CGFloat {
        let pixels = Int((room * scale).rounded())
        return CGFloat((pixels + (pixels >= 0 ? 1 : 0)) / 2) / scale
    }

    static func lineRanges(_ attributed: NSAttributedString, widths: [CGFloat], maxLines: Int) -> [NSRange] {
        let typesetter = CTTypesetterCreateWithAttributedString(attributed as CFAttributedString)
        let length = attributed.length
        func width(_ index: Int) -> CGFloat { max(1, widths[min(index, widths.count - 1)]) }
        var ranges: [NSRange] = []
        var start = 0
        while start < length {
            let count = max(1, CTTypesetterSuggestLineBreak(typesetter, start, Double(width(ranges.count))))
            ranges.append(NSRange(location: start, length: min(count, length - start)))
            start += count
        }
        let text = attributed.string as NSString
        if ranges.count >= 2, ranges.count <= maxLines {
            let last = ranges[ranges.count - 1], before = ranges[ranges.count - 2]
            let lastText = text.substring(with: last).trimmingCharacters(in: .whitespaces)
            // The line before without its trailing spaces, in UTF-16 units as the ranges are.
            var end = before.length
            while end > 0, text.character(at: before.location + end - 1) == 0x20 { end -= 1 }
            let space = (text.substring(with: NSRange(location: before.location, length: end)) as NSString)
                .range(of: " ", options: .backwards)
            if !lastText.contains(" "), space.location != NSNotFound, space.location > 0 {
                let movedStart = before.location + space.location + 1
                let moved = NSRange(location: movedStart, length: last.location + last.length - movedStart)
                let line = attributed.attributedSubstring(from: moved)
                let trimmed = NSMutableAttributedString(attributedString: line)
                while trimmed.string.hasSuffix(" ") { trimmed.deleteCharacters(in: NSRange(location: trimmed.length - 1, length: 1)) }
                let movedWidth = CTLineGetTypographicBounds(CTLineCreateWithAttributedString(trimmed), nil, nil, nil)
                if CGFloat(movedWidth) <= width(ranges.count - 1) {
                    ranges[ranges.count - 2] = NSRange(location: before.location, length: moved.location - before.location)
                    ranges[ranges.count - 1] = moved
                }
            }
        }
        if ranges.count > maxLines, maxLines > 0 {
            let from = ranges[maxLines - 1].location
            ranges = Array(ranges.prefix(maxLines - 1)) + [NSRange(location: from, length: length - from)]
        }
        return ranges
    }

    // MARK: Headers

    private func layoutGroup(_ group: WorkspacesMetalGroup, id: String, top: CGFloat, type: Typography, palette: Palette,
                             builder: inout ListDisplayBuilder) -> CGFloat {
        let context = builder.context
        let trailing = context.width - CGFloat(Self.groupButtonInsetTrailing)
        let line = Self.textHeight(type.footnote, scale: context.scale)
        let height = 4 + 10 + line + 4
        let alpha: CGFloat = group.isArchived ? CGFloat(WorkspaceRow.archivedOpacity) : 1
        // The button's press fill (`cmuxPressFill`: rounded 8 under the label with its padding).
        if context.state.contains(.pressed) {
            let inset = CGFloat(Self.groupButtonInsetTop)
            builder.rect(CGRect(x: 0, y: top + inset, width: trailing, height: height - inset), fill: palette.buttonPressed, radius: 8,
                         tag: WorkspacesMetalController.pressFillTag)
        }
        if isEmphasized(id) {
            // The UIKit list's highlight is the tint at 0.14 (`WorkspacesCollection+Drag.swift`), drawn while the
            // system's drag dims the app's tint: it shows as the label colour at 0.14 (217 on the light page in the
            // parity run's video at 69ac7ef7, where an undimmed tint drew 217,236,254).
            builder.rect(CGRect(x: 8, y: top + 2, width: context.width - 16, height: height - 4), fill: palette.label.withAlpha(0.14), radius: 10)
        }
        let rowTop = top + 14
        let center = rowTop + line / 2
        let chevron = ListSymbol("chevron.right", pointSize: type.footnote.pointSize, weight: UIFont.Weight.semibold.rawValue)
        let metrics = symbolMetrics(chevron)
        builder.symbol(chevron, in: CGRect(x: (type.gutter - metrics.size.width) / 2, y: center - metrics.size.height / 2,
                                           width: metrics.size.width, height: metrics.size.height),
                       tint: palette.label2, rotation: group.isCollapsed ? 0 : .pi / 2, opacity: alpha, tag: "chevron")
        let count = group.isCollapsed ? builder.line(String(group.count), font: type.footnote) : nil
        let room = trailing - type.gutter - 8 - 8 - 8 - (count.map { $0.width + 8 } ?? 0)
        let name = builder.line(group.name, font: type.footnoteSemibold, maxWidth: max(0, room))
        let baseline = rowTop + (line - (type.footnoteSemibold.ascender - type.footnoteSemibold.descender)) / 2 + type.footnoteSemibold.ascender
        builder.text(name, at: CGPoint(x: type.gutter, y: baseline), color: palette.label, opacity: alpha, name: "title")
        let dot = Self.swatch(group.colorHex, dark: context.appearance.isDark) ?? palette.label3
        builder.rect(CGRect(x: type.gutter + name.width + 8, y: center - 4, width: 8, height: 8), fill: dot, radius: 4, opacity: alpha, tag: "dot")
        if let count {
            builder.text(count, at: CGPoint(x: trailing - count.width, y: baseline), color: palette.label2, opacity: alpha, tag: "count")
        }
        return height
    }

    private func layoutFolder(name: String, count: Int, top: CGFloat, type: Typography, palette: Palette,
                              builder: inout ListDisplayBuilder) -> CGFloat {
        let trailing = builder.context.width - 20
        let line = Self.textHeight(type.footnote, scale: builder.context.scale)
        let rowTop = top + 10 + 6
        let center = rowTop + line / 2
        let folder = ListSymbol("folder", pointSize: type.footnote.pointSize)
        let metrics = symbolMetrics(folder)
        builder.symbol(folder, in: CGRect(x: (type.gutter - metrics.size.width) / 2, y: center - metrics.size.height / 2,
                                          width: metrics.size.width, height: metrics.size.height), tint: palette.label2)
        let countLine = builder.line(String(count), font: type.footnote)
        let title = builder.line(name, font: type.footnoteSemibold, maxWidth: max(0, trailing - type.gutter - 8 - countLine.width - 16))
        let baseline = rowTop + (line - (type.footnoteSemibold.ascender - type.footnoteSemibold.descender)) / 2 + type.footnoteSemibold.ascender
        builder.text(title, at: CGPoint(x: type.gutter, y: baseline), color: palette.label)
        builder.text(countLine, at: CGPoint(x: trailing - countLine.width, y: baseline), color: palette.label2)
        return 10 + 6 + line + 2
    }

    // MARK: Colours

    /// `WorkspaceSwatch.color(stored:)` as a resolved colour: a palette name's hue and chroma (the Mac's
    /// `GroupColor.swatch`), or `#RRGGBB`.
    static func swatch(_ stored: String?, dark: Bool) -> ListColor? {
        if let palette = WorkspaceColor(stored: stored) {
            let (hue, chroma) = palette.hueAndChroma
            return hsb(hue: hue / 360, saturation: (dark ? 0.40 : 0.42) * chroma, brightness: dark ? 0.68 : 0.64)
        }
        guard let stored, stored.hasPrefix("#"), stored.count >= 7, let value = UInt32(stored.dropFirst().prefix(6), radix: 16) else { return nil }
        return ListColor(hex: value)
    }

    /// HSB to sRGB, as `UIColor(hue:saturation:brightness:alpha:)` converts it.
    static func hsb(hue: Double, saturation: Double, brightness: Double) -> ListColor {
        let h = (hue - hue.rounded(.down)) * 6
        let i = Int(h) % 6
        let f = h - Double(Int(h))
        let p = brightness * (1 - saturation)
        let q = brightness * (1 - saturation * f)
        let t = brightness * (1 - saturation * (1 - f))
        let (r, g, b): (Double, Double, Double) = switch i {
        case 0: (brightness, t, p)
        case 1: (q, brightness, p)
        case 2: (p, brightness, t)
        case 3: (p, q, brightness)
        case 4: (t, p, brightness)
        default: (brightness, p, q)
        }
        return ListColor(r: Float(r), g: Float(g), b: Float(b))
    }
}
#endif
