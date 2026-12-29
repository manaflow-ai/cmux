import AppKit
import CmuxNextDesign
@testable import CmuxNextPalette
import Testing

@MainActor @Suite struct PaletteRailRowViewCacheTests {
    @Test func cachesFormattingMeasurementsAndLayoutAcrossSelectionAndDensity() {
        let row = PaletteRailRowView(frame: NSRect(x: 0, y: 0, width: 160, height: 28))
        var countFormats = 0
        var countMeasures = 0
        var titleMeasures = 0
        var configures = 0
        var layoutPasses = 0
        row.formatCount = { value in
            countFormats += 1
            return value.formatted()
        }
        row.measureCountMetrics = { field in
            countMeasures += 1
            return (PaletteText.fittingWidth(field), PaletteText.height(field))
        }
        row.measureTitleHeight = { field in
            titleMeasures += 1
            return PaletteText.height(field)
        }
        row.onConfigure = { configures += 1 }
        row.onLayoutPass = { layoutPasses += 1 }

        let entry = PaletteV2RailEntry(group: .workspaces, count: 12)
        let tight = DensityTokens(id: "tight", name: "Tight", spacing: 0.5)
        let wide = DensityTokens(id: "wide", name: "Wide", spacing: 2.0)

        DensityTokens.$scoped.withValue(tight) {
            row.configure(entry, isChosen: false)
            #expect(configures == 1)
            #expect(countFormats == 1)

            row.configure(entry, isChosen: false)
            #expect(configures == 1)
            #expect(countFormats == 1)

            row.configure(entry, isChosen: true)
            #expect(configures == 2)
            #expect(countFormats == 1)

            row.layout()
            #expect(countMeasures == 1)
            #expect(titleMeasures == 1)
            #expect(layoutPasses == 1)

            row.layout()
            #expect(countMeasures == 1)
            #expect(titleMeasures == 1)
            #expect(layoutPasses == 1)
        }

        DensityTokens.$scoped.withValue(wide) {
            row.layout()
            #expect(layoutPasses == 2)
        }

        row.configure(PaletteV2RailEntry(group: .workspaces, count: 15), isChosen: true)
        #expect(countFormats == 2)
        row.layout()
        #expect(countMeasures == 2)
        #expect(titleMeasures == 1)
    }
}
