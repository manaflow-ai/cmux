import AppKit
import CmuxNextDesign
@testable import CmuxNextPalette
import Testing

@MainActor
@Suite struct PalettePreviewPaneCacheTests {
    @Test func cachesThemeIconAndLineLabelWidthsAcrossLayoutsReloadsAndDensitySpacing() {
        _ = NSApplication.shared
        let compact = DensityPreset.compact.tokens
        let wideSpacing = DensityTokens(
            id: "wide-spacing",
            name: "Wide Spacing",
            level: compact.level,
            spacing: 2.0,
            fontSize: compact.fontSize
        )

        let pane = DensityTokens.$scoped.withValue(compact) {
            PalettePreviewPaneView(frame: NSRect(x: 0, y: 0, width: 260, height: 320))
        }

        var iconResolves = 0
        var labelMeasures = 0
        var themeApplies = 0
        pane.resolveIcon = { _, _, _ in
            iconResolves += 1
            return NSImage(size: NSSize(width: 16, height: 16))
        }
        pane.measureLineLabelWidth = { label in
            labelMeasures += 1
            return PaletteText.fittingWidth(label)
        }
        pane.onApplyTheme = { themeApplies += 1 }

        let item = PaletteItem(
            id: "ws-1",
            title: "cmux",
            subtitle: "main branch",
            accessory: "Workspace",
            symbol: "terminal",
            primary: PaletteCommand(id: "open", title: "Open", effect: .perform {})
        )

        var firstMeasureCount = 0
        DensityTokens.$scoped.withValue(compact) {
            pane.show(item, version: 1)
            #expect(iconResolves == 1)

            // First layout applies theme and measures each fact label once.
            pane.layout()
            #expect(themeApplies == 1)
            firstMeasureCount = labelMeasures
            #expect(firstMeasureCount > 0)

            // Repeated resize layouts with unchanged theme and facts skip both theme writes and CoreText label measures.
            pane.frame = NSRect(x: 0, y: 0, width: 300, height: 320)
            pane.layout()
            pane.frame = NSRect(x: 0, y: 0, width: 280, height: 340)
            pane.layout()
            #expect(themeApplies == 1)
            #expect(labelMeasures == firstMeasureCount)

            // Reloading results (version bump) with same symbol skips icon lookup and keeps unchanged label widths cached.
            var renamed = item
            renamed.title = "cmux-next"
            pane.show(renamed, version: 2)
            #expect(iconResolves == 1)
            pane.layout()
            #expect(labelMeasures == firstMeasureCount)

            // Switching to an item with a different symbol resolves the new icon once.
            var other = item
            other.symbol = "folder"
            pane.show(other, version: 3)
            #expect(iconResolves == 2)
        }

        // Changing density spacing (Metrics.space2) with the same font invalidates cached line-label widths.
        DensityTokens.$scoped.withValue(wideSpacing) {
            #expect(Metrics.space2 > DensityTokens.$scoped.withValue(compact) { Metrics.space2 })
            pane.layout()
            #expect(labelMeasures == firstMeasureCount * 2)
            pane.layout()
            #expect(labelMeasures == firstMeasureCount * 2)
        }
    }
}
