import CoreGraphics
import CmuxNextDesign
@testable import CmuxNextSidebar
import Foundation

// A test-only copy of the Swift sidebar region layout as it stood before it moved to the Rust op
// `sidebar_region_layout` (SidebarRegionLayout.make, SectionFlow.place and its helpers, at b87e6f339364), kept so
// SidebarRegionLayoutRustParityTests can check the Rust-backed layout against it byte for byte.

nonisolated enum LegacySidebarRegion {
    static func make(sections: [LayoutSection], width: CGFloat, look: SectionsLookVariant,
                     collapsed: Set<LayoutSectionID>, metrics m: SidebarRegionMetrics,
                     labelWidths: [LayoutItemID: CGFloat] = [:], appHeights: [LayoutSectionID: CGFloat] = [:],
                     iconWidths: [LayoutItemID: CGFloat] = [:]) -> SidebarRegionLayout {
        // An app section shows only with content (a height from its provider).
        let shown = sections.filter { section in
            switch section.content {
            case .items: !section.items.isEmpty || header(section, look) != nil || emptyTitle(section) != nil
            case .app: (appHeights[section.id] ?? 0) > 0
            default: false
            }
        }
        guard !shown.isEmpty else { return SidebarRegionLayout.empty }
        var result = SidebarRegionLayout.empty
        var y = m.topPadding ?? m.padding
        var capped = y
        if m.leadingSeparator, look.separatesSections {
            result.separators.append(CGRect(x: 0, y: (y - m.lineWidth) / 2, width: width, height: m.lineWidth))
            result.separatorKeys.append(SidebarRegionLayout.leadingSeparatorKey)
        }
        for (index, section) in shown.enumerated() {
            if index > 0 {
                // No line under Home's section (Lawrence 2026-11-13: "get rid of line under "home""); its gap stays.
                if look.separatesSections, shown[index - 1].id != SidebarLayoutDocument.topSectionID {
                    result.separators.append(CGRect(x: 0, y: y + (m.sectionGap - m.lineWidth) / 2, width: width, height: m.lineWidth))
                    result.separatorKeys.append(section.id.rawValue)
                }
                y += m.sectionGap
                capped += m.sectionGap
            }
            // A tiles section sits on its own card in every look: the tonal
            // step, plus a section gap below it, sets it apart from the list.
            let tiled = if case .tiles = LegacySectionFlow.mode(section, look: look) { true } else { false }
            let carded = SidebarRegionLayout.isCarded(section, look: look)
            let x = carded ? m.inset : 0
            let innerWidth = max(0, width - x * 2)
            let top = y
            if carded { y += m.cardPadding }
            var sectionCapped: CGFloat = carded ? m.cardPadding * 2 : 0
            let title = header(section, look) ?? emptyTitle(section)
            if title != nil {
                result.rows.append(SidebarRegionRow(kind: .header(section.id), frame: CGRect(x: x, y: y, width: innerWidth, height: m.headerHeight)))
                y += m.headerHeight
                sectionCapped += m.headerHeight
            }
            if !(title != nil && collapsed.contains(section.id)) {
                if section.content == .app, let height = appHeights[section.id] {
                    result.rows.append(SidebarRegionRow(kind: .app(section.id), frame: CGRect(x: x, y: y, width: innerWidth, height: height)))
                    y += height
                    sectionCapped += height
                } else if let mode = LegacySectionFlow.mode(section, look: look) {
                    let flowInset = tiled ? m.cardPadding : m.inset
                    let flow = LegacySectionFlow.place(section, mode: mode, x: x + flowInset, y: y, width: max(0, innerWidth - flowInset * 2),
                                                 labelWidths: labelWidths, iconWidths: iconWidths, metrics: m)
                    result.rows += flow.rows
                    y += flow.height
                    let lines = min(flow.lines, section.maxRows ?? flow.lines)
                    sectionCapped += CGFloat(lines) * flow.lineHeight + CGFloat(max(0, lines - 1)) * flow.gap
                } else {
                    for (index, item) in section.items.enumerated() {
                        if index > 0 { y += m.rowGap }
                        let rowWidth = max(0, innerWidth - SidebarRegionLayout.itemTrailingTrim(section, look: look, metrics: m))
                        if item.showsLabel {
                            result.rows.append(SidebarRegionRow(kind: .item(item.id, section: section.id),
                                                                frame: CGRect(x: x, y: y, width: rowWidth, height: m.rowHeight)))
                        } else {
                            // Hide Label on a list item draws its icon alone on the glyph column (Rust list_row, #79021).
                            let side = m.rowHeight
                            let shift = m.glyphColumn.map { max(0, $0 - side / 2) } ?? 0
                            result.rows.append(SidebarRegionRow(kind: .tile(item.id, section: section.id),
                                                                frame: CGRect(x: x + shift, y: y, width: min(side, max(0, rowWidth - shift)),
                                                                              height: side)))
                        }
                        y += m.rowHeight
                    }
                    let lines = min(section.items.count, section.maxRows ?? section.items.count)
                    sectionCapped += CGFloat(lines) * m.rowHeight + CGFloat(max(0, lines - 1)) * m.rowGap
                }
            }
            if carded {
                y += m.cardPadding
                if tiled { result.tiledCards.insert(result.cards.count) }
                result.cards.append(CGRect(x: x, y: top, width: innerWidth, height: y - top))
                result.cardSections.append(section.id)
            }
            result.sectionFrames.append(CGRect(x: 0, y: top, width: width, height: y - top))
            result.sectionIDs.append(section.id)
            capped += sectionCapped
            if tiled {
                y += m.sectionGap
                capped += m.sectionGap
            }
        }
        y += m.bottomPadding ?? m.padding
        capped += m.bottomPadding ?? m.padding
        result.height = y
        result.cappedHeight = min(capped, y)
        return result
    }

    static func emptyTitle(_ section: LayoutSection) -> String? {
        section.content == .items && section.items.isEmpty ? section.headerTitle : nil
    }

    static func header(_ section: LayoutSection, _ look: SectionsLookVariant) -> String? {
        look.showsHeaders ? section.headerTitle : nil
    }

    static func pinnedHeight(_ layout: SidebarRegionLayout, available: CGFloat, share: CGFloat) -> CGFloat {
        min(layout.cappedHeight, max(0, available * share))
    }

    static func bandHeights(above: SidebarRegionLayout, below: SidebarRegionLayout, available: CGFloat,
                            preferences p: SidebarSectionsPreferences, minimumList: CGFloat,
                            bandFloor: CGFloat = 0) -> (above: CGFloat, below: CGFloat) {
        var a = above.cappedHeight, b = below.cappedHeight
        if p.pinnedBandsScroll {
            a = pinnedHeight(above, available: available, share: CGFloat(p.topBandMaxShare))
            b = pinnedHeight(below, available: available, share: CGFloat(p.bottomBandMaxShare))
        }
        let room = max(0, available - minimumList)
        if a + b > room, a + b > 0 {
            let scale = room / (a + b)
            a = floor(a * scale)
            b = floor(b * scale)
        }
        return (max(a, min(above.cappedHeight, bandFloor)), max(b, min(below.cappedHeight, bandFloor)))
    }
}

nonisolated enum LegacySectionFlow {
    enum Mode: Hashable {
        /// Tiles in columns (nil = as many as fit).
        case grid(columns: Int?)
        /// Large labeled tiles in columns (nil = as many as fit).
        case tiles(columns: Int?)
        /// One line; labels while they fit unless `iconsOnly`.
        case inline(iconsOnly: Bool)
    }

    struct Result {
        var rows: [SidebarRegionRow]
        var height: CGFloat
        var lines: Int
        var lineHeight: CGFloat
        var gap: CGFloat = 0
        /// The line gap a placement chose itself (an icon line has none).
        var fixedGap: CGFloat?
    }

    /// The mode `section` uses in `look`, or nil for rows (always nil for the
    /// pinned section). Precedence: the section's own arrangement when it is
    /// inline or grid; otherwise (a list, the default) the tray and
    /// lines-icons looks tile built-in sections. The look only styles; it
    /// never overrides a choice.
    static func mode(_ section: LayoutSection, look: SectionsLookVariant) -> Mode? {
        // Pinned workspaces are rows whatever a stored document says: a grid saved before
        // 2026-10-26 drew them as square tiles (user: "look like normal workspaces").
        if section.id.rawValue == SidebarDocStore.pinnedSection { return nil }
        switch section.arrangement.layout {
        case .inline: return .inline(iconsOnly: false)
        case .grid: return .grid(columns: section.arrangement.columns)
        case .tiles: return .tiles(columns: section.arrangement.columns)
        case .list: break
        }
        switch look.tiling(section) {
        case .grid: return .grid(columns: nil)
        case .buttons: return .inline(iconsOnly: true)
        case nil: return nil
        }
    }

    /// `labelWidths`: each item's icon + label width (inline); a missing
    /// entry means icon only. `iconWidths`: an icon-only item wider than a
    /// square on an icon line.
    static func place(_ section: LayoutSection, mode: Mode, x: CGFloat, y: CGFloat, width: CGFloat,
                      labelWidths: [LayoutItemID: CGFloat], iconWidths: [LayoutItemID: CGFloat] = [:],
                      metrics m: SidebarRegionMetrics) -> Result {
        let items = section.items
        guard !items.isEmpty else { return Result(rows: [], height: 0, lines: 0, lineHeight: 0) }
        var result = placeLines(section, mode: mode, x: x, y: y, width: width, labelWidths: labelWidths, iconWidths: iconWidths, metrics: m)
        result.gap = result.fixedGap ?? section.arrangement.gap.map { CGFloat($0) } ?? m.tileGap
        return result
    }

    private static func placeLines(_ section: LayoutSection, mode: Mode, x: CGFloat, y: CGFloat, width: CGFloat,
                                   labelWidths: [LayoutItemID: CGFloat], iconWidths: [LayoutItemID: CGFloat],
                                   metrics m: SidebarRegionMetrics) -> Result {
        let items = section.items
        let gap = section.arrangement.gap.map { CGFloat($0) } ?? m.tileGap
        let align = section.arrangement.align
        switch mode {
        case let .grid(columns):
            if let columns, items.contains(where: { $0.span != nil }) {
                return placeSpans(section, columns: columns, x: x, y: y, width: width, gap: gap,
                                  labelWidths: labelWidths, metrics: m)
            }
            return placeColumns(section, columns: columns, x: x, y: y, width: width, gap: gap, align: align,
                                lineHeight: m.tileHeight, metrics: m)
        case let .tiles(columns):
            // Labeled tiles always fill the line, so a short last line
            // keeps the column width of the lines above it.
            return placeColumns(section, columns: columns, x: x, y: y, width: width, gap: gap, align: .fill,
                                lineHeight: m.favoriteHeight, metrics: m)
        case let .inline(iconsOnly):
            if let column = m.glyphColumn, iconsOnly || items.allSatisfy({ labelWidths[$0.id] == nil }) {
                return placeIconLine(section, column: column, x: x, y: y, width: width, iconWidths: iconWidths, metrics: m)
            }
            let icon = m.iconButtonWidth
            let chips = items.map { labelWidths[$0.id] ?? icon }
            let chipTotal = chips.reduce(0, +) + gap * CGFloat(items.count - 1)
            if !iconsOnly, chipTotal <= width {
                let byID = Dictionary(uniqueKeysWithValues: zip(items.map(\.id), chips))
                return lay([items], kind: { labelWidths[$0] == nil ? .tile($0, section: section.id) : .chip($0, section: section.id) }, widths: { byID[$0] ?? icon }, x: x, y: y,
                           width: width, gap: gap, align: align, lineHeight: m.rowHeight)
            }
            let perLine = max(1, Int((width + gap) / (icon + gap)))
            return lay(chunk(items, perLine), kind: { .tile($0, section: section.id) }, widths: { _ in icon }, x: x, y: y,
                       width: width, gap: gap, align: align, lineHeight: m.rowHeight)
        }
    }

    /// A line of icon-only items (F1): row-height squares, no gap unless
    /// the section sets one, wrapped when they do not fit. Leading lines
    /// put the first glyph on the rows' glyph column.
    private static func placeIconLine(_ section: LayoutSection, column: CGFloat, x: CGFloat, y: CGFloat, width: CGFloat,
                                      iconWidths: [LayoutItemID: CGFloat], metrics m: SidebarRegionMetrics) -> Result {
        let side = m.rowHeight
        let gap = section.arrangement.gap.map { CGFloat($0) } ?? 0
        let align = section.arrangement.align
        let shift = align == .leading ? max(0, column - side / 2) : 0
        let widest = section.items.map { iconWidths[$0.id] ?? side }.max() ?? side
        let perLine = max(1, Int((width - shift + gap) / (widest + gap)))
        var result = lay(chunk(section.items, perLine), kind: { .tile($0, section: section.id) }, widths: { iconWidths[$0] ?? side },
                         x: x + shift, y: y, width: max(0, width - shift), gap: gap, align: align, lineHeight: side)
        result.fixedGap = gap
        return result
    }

    /// Equal tiles in `columns` (nil = as many as fit at the minimum tile
    /// width). Fitted columns (or fill) stretch the tiles to the width;
    /// fixed columns keep the tile size and place every line by the
    /// leftover of a full line, so columns line up.
    private static func placeColumns(_ section: LayoutSection, columns: Int?, x: CGFloat, y: CGFloat, width: CGFloat, gap: CGFloat,
                                     align: SectionArrangement.Alignment, lineHeight: CGFloat, metrics m: SidebarRegionMetrics) -> Result {
        let fit = max(1, Int((width + gap) / (m.tileMinWidth + gap)))
        let count = min(max(columns ?? fit, 1), fit)
        let stretched = align == .fill || columns == nil
        let tileWidth = stretched ? (width - CGFloat(count - 1) * gap) / CGFloat(count) : m.tileMinWidth
        return lay(chunk(section.items, count), kind: { .tile($0, section: section.id) }, widths: { _ in tileWidth }, x: x, y: y,
                   width: width, gap: gap, align: stretched ? .leading : align, lineHeight: lineHeight,
                   fullLine: CGFloat(count) * (tileWidth + gap) - gap)
    }

    /// A grid with spans (R53): lines of `columns` equal columns; an item
    /// takes `span` of them (one when nil) and moves to the next line when
    /// it does not fit. A labeled item draws icon and label, others icon
    /// only; lines are row height. On a line with a labeled item, an
    /// icon-only item is a row-height square, so its glyph has the same room
    /// on all sides (Lawrence 2026-10-05, the account beside Settings); the
    /// labeled items take up the difference.
    private static func placeSpans(_ section: LayoutSection, columns: Int, x: CGFloat, y: CGFloat, width: CGFloat, gap: CGFloat,
                                   labelWidths: [LayoutItemID: CGFloat], metrics m: SidebarRegionMetrics) -> Result {
        let unit = max(0, (width - CGFloat(columns - 1) * gap) / CGFloat(columns))
        var lineItems: [[(item: LayoutItem, span: Int)]] = []
        var column = 0
        for item in section.items {
            let span = min(max(item.span ?? 1, 1), columns)
            if lineItems.isEmpty || column + span > columns {
                lineItems.append([])
                column = 0
            }
            lineItems[lineItems.count - 1].append((item, span))
            column += span
        }
        var rows: [SidebarRegionRow] = []
        for (line, items) in lineItems.enumerated() {
            let labeled = items.map { $0.item.showsLabel && labelWidths[$0.item.id] != nil }
            var widths = items.map { CGFloat($0.span) * unit + CGFloat($0.span - 1) * gap }
            if labeled.contains(true) {
                var grown: CGFloat = 0
                for index in widths.indices where !labeled[index] {
                    grown += m.rowHeight - widths[index]
                    widths[index] = m.rowHeight
                }
                let labeledSpans = items.indices.filter { labeled[$0] }.map { CGFloat(items[$0].span) }.reduce(0, +)
                for index in widths.indices where labeled[index] {
                    widths[index] = max(0, widths[index] - grown * CGFloat(items[index].span) / labeledSpans)
                }
            }
            var itemX = x
            for (index, entry) in items.enumerated() {
                let kind: SidebarRegionRow.Kind = labeled[index] ? .chip(entry.item.id, section: section.id) : .tile(entry.item.id, section: section.id)
                rows.append(SidebarRegionRow(kind: kind, frame: CGRect(x: itemX, y: y + CGFloat(line) * (m.rowHeight + gap),
                                                                       width: widths[index], height: m.rowHeight)))
                itemX += widths[index] + gap
            }
        }
        let lines = lineItems.count
        let height = CGFloat(lines) * m.rowHeight + CGFloat(max(0, lines - 1)) * gap
        return Result(rows: rows, height: height, lines: lines, lineHeight: m.rowHeight)
    }

    private static func chunk(_ items: [LayoutItem], _ size: Int) -> [[LayoutItem]] {
        stride(from: 0, to: items.count, by: size).map { Array(items[$0..<min($0 + size, items.count)]) }
    }

    private static func lay(_ lines: [[LayoutItem]], kind: (LayoutItemID) -> SidebarRegionRow.Kind, widths: (LayoutItemID) -> CGFloat,
                            x: CGFloat, y: CGFloat, width: CGFloat, gap: CGFloat, align: SectionArrangement.Alignment,
                            lineHeight: CGFloat, fullLine: CGFloat? = nil) -> Result {
        var rows: [SidebarRegionRow] = []
        for (index, line) in lines.enumerated() {
            let w = line.map { widths($0.id) }
            let used = fullLine ?? (w.reduce(0, +) + gap * CGFloat(max(0, line.count - 1)))
            let leftover = max(0, width - used)
            var cursor: CGFloat
            var spacing = gap
            // Where fill puts all of the leftover, between labeled chips and
            // the icon-only tiles after them.
            var split: Int?
            switch align {
            case .leading: cursor = x
            case .center: cursor = x + leftover / 2
            case .trailing: cursor = x + leftover
            case .fill:
                cursor = x
                // Labeled items stay leading and icon-only items after them
                // group at the trailing edge (Settings, then the studio and
                // the avatar); otherwise two or more spread to both edges
                // and one stays leading.
                let tiles = line.map { if case .tile = kind($0.id) { true } else { false } }
                if let first = tiles.firstIndex(of: true), first > 0, !tiles[first...].contains(false) {
                    split = first
                } else if line.count > 1 {
                    spacing = gap + leftover / CGFloat(line.count - 1)
                }
            }
            let lineY = y + CGFloat(index) * (lineHeight + gap)
            for (position, (item, itemWidth)) in zip(line, w).enumerated() {
                if position == split { cursor += leftover }
                rows.append(SidebarRegionRow(kind: kind(item.id), frame: CGRect(x: cursor, y: lineY, width: itemWidth, height: lineHeight)))
                cursor += itemWidth + spacing
            }
        }
        let height = CGFloat(lines.count) * lineHeight + CGFloat(max(0, lines.count - 1)) * gap
        return Result(rows: rows, height: height, lines: lines.count, lineHeight: lineHeight)
    }
}
