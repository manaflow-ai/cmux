import AppKit
import CmuxNextDesign
@testable import CmuxNextPalette
import Testing

@MainActor
@Suite struct PaletteRowCellCacheTests {
    private func makeRow(id: String = "row", title: String = "Open Workspace", subtitle: String? = "Workspace path",
                         symbol: String? = "command", highlights: [Int] = [], subtitleHighlights: [Int] = []) -> PaletteRow {
        var item = PaletteItem(
            id: id,
            title: title,
            subtitle: subtitle,
            symbol: symbol,
            primary: PaletteCommand(id: "cmd", title: title, effect: .perform {})
        )
        item.subtitleHighlights = subtitleHighlights
        return PaletteRow(item: item, highlights: highlights, score: 100)
    }

    @Test func symbolCacheReusesHitsAndNeverCachesNilMisses() {
        _ = NSApplication.shared
        let cell = PaletteRowCell(frame: NSRect(x: 0, y: 0, width: 320, height: 36))
        var calls: [String] = []
        var shouldReturnImage = false
        cell.resolveSymbol = { name, _ in
            calls.append(name)
            return shouldReturnImage ? NSImage(size: NSSize(width: 14, height: 14)) : nil
        }

        // Nil miss must not be cached and must retry on reconfigure.
        cell.configure(makeRow(symbol: "missing.symbol"), isSelected: false)
        cell.configure(makeRow(symbol: "missing.symbol"), isSelected: false)
        #expect(calls == ["missing.symbol", "missing.symbol"])

        // Once resolved, switching away and back hits the per-instance cache.
        shouldReturnImage = true
        cell.configure(makeRow(symbol: "terminal"), isSelected: false)
        cell.configure(makeRow(symbol: "folder"), isSelected: false)
        cell.configure(makeRow(symbol: "terminal"), isSelected: false)
        #expect(calls == ["missing.symbol", "missing.symbol", "terminal", "folder"])
    }

    @Test func titleAndSubtitleAttributedBuildersSkipUnchangedAppearanceReapply() {
        _ = NSApplication.shared
        let cell = PaletteRowCell(frame: NSRect(x: 0, y: 0, width: 320, height: 36))
        var titleBuilds = 0
        var subtitleBuilds = 0
        cell.buildHighlightedTitle = { text, positions, face in
            titleBuilds += 1
            return PaletteRowCell.highlighted(text, positions, face: face)
        }
        cell.buildHighlightedSubtitle = { text, positions in
            subtitleBuilds += 1
            return PaletteRowCell.highlightedSubtitle(text, positions)
        }

        let row = makeRow(title: "Open Terminal", subtitle: "Workspace alpha", highlights: [0, 1, 2, 5], subtitleHighlights: [0, 1, 10])
        cell.configure(row, isSelected: false)
        #expect(titleBuilds == 1)
        #expect(subtitleBuilds == 1)

        // Selection toggle and repeated appearance notifications with unchanged colors reuse rendered strings.
        cell.configure(row, isSelected: true)
        cell.viewDidChangeEffectiveAppearance()
        #expect(titleBuilds == 1)
        #expect(subtitleBuilds == 1)

        // Changing highlights invalidates cleanly.
        let updated = makeRow(title: "Open Terminal", subtitle: "Workspace alpha", highlights: [5, 6], subtitleHighlights: [10, 11])
        cell.configure(updated, isSelected: true)
        #expect(titleBuilds == 2)
        #expect(subtitleBuilds == 2)
    }

    @Test func coalescedHighlightRunsPreserveCharacterRanges() {
        _ = NSApplication.shared
        let title = PaletteRowCell.highlighted("abcdef", [1, 2, 4], face: nil)
        #expect(title.string == "abcdef")
        let baseFont = title.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        let hi1 = title.attribute(.font, at: 1, effectiveRange: nil) as? NSFont
        let hi2 = title.attribute(.font, at: 2, effectiveRange: nil) as? NSFont
        let mid = title.attribute(.font, at: 3, effectiveRange: nil) as? NSFont
        let hi4 = title.attribute(.font, at: 4, effectiveRange: nil) as? NSFont
        #expect(hi1 == hi2)
        #expect(hi1 == hi4)
        #expect(baseFont == mid)
        #expect(hi1 != baseFont)

        let subtitle = PaletteRowCell.highlightedSubtitle("hello world", [0, 1, 6, 7])
        #expect(subtitle.string == "hello world")
        let subBase = subtitle.attribute(.font, at: 2, effectiveRange: nil) as? NSFont
        let subHi0 = subtitle.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        let subHi6 = subtitle.attribute(.font, at: 6, effectiveRange: nil) as? NSFont
        #expect(subHi0 == subHi6)
        #expect(subHi0 != subBase)
    }

    @Test func clearingSubtitleHighlightsOnSameTextResetsAttributedStyling() {
        _ = NSApplication.shared
        let cell = PaletteRowCell()
        cell.configure(makeRow(title: "Open Terminal", subtitle: "Workspace alpha", highlights: [], subtitleHighlights: [10, 11]), isSelected: false)
        let subFields = cell.subviews.compactMap { $0 as? NSTextField }.filter { $0.stringValue == "Workspace alpha" }
        #expect(subFields.count == 1)
        let subField = subFields[0]
        let hiFontBefore = subField.attributedStringValue.attribute(.font, at: 10, effectiveRange: nil) as? NSFont
        let plainFontBefore = subField.attributedStringValue.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        #expect(hiFontBefore != plainFontBefore)

        cell.configure(makeRow(title: "Open Terminal", subtitle: "Workspace alpha", highlights: [], subtitleHighlights: []), isSelected: false)
        let fontAt0After = subField.attributedStringValue.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        let fontAt10After = subField.attributedStringValue.attribute(.font, at: 10, effectiveRange: nil) as? NSFont
        #expect(fontAt0After == fontAt10After)
    }
}
