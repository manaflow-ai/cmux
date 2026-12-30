import AppKit
@testable import CmuxNextMacScreen
import Testing

/// Caches hot-path CoreText/paragraph/attributed-title work on MacScreen Look A controls and ``MacScreenText``.
@MainActor @Suite struct MacScreenLookAControlsCacheTests {
    @Test func scopeSegmentSkipsAttributedTitleRebuildOnHighlightAndInvalidatesOnSelectionOrTitleMode() {
        let segment = MacScreenScopeSegment("View", scope: .view, symbol: "eye")
        var titleBuilds = 0
        segment.makeAttributedTitle = { text, font, ink in
            titleBuilds += 1
            return NSAttributedString(string: text, attributes: [.foregroundColor: ink, .font: font])
        }

        // Highlight toggles change fill only, not title ink or font.
        segment.isHighlighted = true
        segment.isHighlighted = false
        segment.isHighlighted = false
        #expect(titleBuilds == 0)

        // Selection change switches ink (secondary -> primary) and rebuilds once.
        segment.isSelected = true
        #expect(titleBuilds == 1)
        segment.isHighlighted = true
        segment.isHighlighted = false
        #expect(titleBuilds == 1)

        // Hiding title invalidates and rebuilds once.
        segment.showsTitle = false
        #expect(titleBuilds == 2)
    }

    @Test func statsPanelCachesParagraphStyleAcrossLiveValueTicksAndInvalidatesOnLabelChange() {
        let panel = MacScreenStatsPanel(frame: NSRect(x: 0, y: 0, width: 220, height: 120))
        var measuredLabels: [String] = []
        panel.measureLabelWidth = { label, _ in
            measuredLabels.append(label)
            return CGFloat(label.count) * 7
        }

        panel.show([(label: "Rate", value: "60 fps"), (label: "RTT", value: "12 ms")], strained: false)
        #expect(measuredLabels == ["Rate", "RTT"])

        // Live stats ticks with the same labels reuse the cached immutable paragraph style.
        panel.show([(label: "Rate", value: "59 fps"), (label: "RTT", value: "14 ms")], strained: false)
        panel.show([(label: "Rate", value: "30 fps"), (label: "RTT", value: "48 ms")], strained: true)
        #expect(measuredLabels == ["Rate", "RTT"])

        let s1 = panel.fittingSize
        let s2 = panel.fittingSize
        #expect(s1 == s2)

        // Changing the label list invalidates and re-measures.
        panel.show([(label: "Rate", value: "60 fps"), (label: "Codec", value: "HEVC")], strained: false)
        #expect(measuredLabels == ["Rate", "RTT", "Rate", "Codec"])
    }

    @Test func macScreenTextUsesImmutableParagraphStyleAndPreservesEmphasizedRunsAcrossRepeatApply() throws {
        let label = MacScreenText("Press Cmd+K to search", font: MacScreenType.detail, emphasizedRuns: ["Cmd+K"])
        let colors = MacScreenColors()
        label.apply(colors)
        let first = label.attributedStringValue
        let style = try #require(first.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        #expect(!(style is NSMutableParagraphStyle))
        label.apply(colors)
        #expect(label.attributedStringValue.isEqual(to: first))
    }
}
