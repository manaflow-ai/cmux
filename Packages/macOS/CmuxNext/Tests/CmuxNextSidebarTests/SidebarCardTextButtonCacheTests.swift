import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

@MainActor
@Suite struct SidebarCardTextButtonCacheTests {
    @Test func cardTextButtonCachesMetricsAndLayerColorsAndInvalidatesOnTitleDensityAndAppearance() {
        _ = NSApplication.shared
        let compact = DensityPreset.compact.tokens
        let roomy = DensityTokens(id: "roomy-card-btn-test", name: "Roomy", level: 1.75, spacing: 1.25, fontSize: 18)

        let button = SidebarCardTextButton(frame: .zero)
        button.appearance = NSAppearance(named: .aqua)

        var labelMeasures = 0
        button.measureLabel = { label in
            labelMeasures += 1
            return (ceil(label.naturalSize.width), ceil(label.intrinsicContentSize.height))
        }
        var layerApplies = 0
        button.onApplyLayer = { layerApplies += 1 }

        DensityTokens.$scoped.withValue(compact) {
            button.configure(title: "Hide", help: "Hide notice")
            let w1 = button.fittingWidth
            button.frame = NSRect(x: 0, y: 0, width: w1, height: SidebarCardTextButton.height)
            button.layout()
            let w2 = button.fittingWidth
            #expect(labelMeasures == 1)
            #expect(w1 == w2)

            // Identical configure is a no-op and preserves measurement cache.
            button.configure(title: "Hide", help: "Hide notice")
            _ = button.fittingWidth
            #expect(labelMeasures == 1)

            // New title invalidates measurement cache.
            button.configure(title: "Dismiss", help: "Dismiss notice")
            _ = button.fittingWidth
            #expect(labelMeasures == 2)

            // updateLayer skips redundant writes at unchanged appearance/focus/hover.
            button.updateLayer()
            #expect(layerApplies == 1)
            button.updateLayer()
            #expect(layerApplies == 1)

            // Appearance flip invalidates resolved layer colors.
            button.appearance = NSAppearance(named: .darkAqua)
            button.updateLayer()
            #expect(layerApplies == 2)
        }

        // Density/font change invalidates cached label metrics.
        let beforeRoomy = labelMeasures
        DensityTokens.$scoped.withValue(roomy) {
            _ = button.fittingWidth
        }
        #expect(labelMeasures == beforeRoomy + 1)
    }
}
