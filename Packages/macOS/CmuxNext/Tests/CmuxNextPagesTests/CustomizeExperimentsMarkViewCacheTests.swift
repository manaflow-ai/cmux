import AppKit
import CmuxNextDesign
@testable import CmuxNextPages
import Testing

@MainActor
@Suite struct CustomizeExperimentsMarkViewCacheTests {
    @Test func markViewAndQuietTextButtonCacheColorsAndMetricsAcrossRepeatPasses() {
        _ = NSApplication.shared
        let compact = DensityPreset.compact.tokens
        let roomy = DensityTokens(id: "roomy-exp-test", name: "Roomy", level: 1.75, spacing: 1.25, fontSize: 18)

        let mark = CustomizeExperimentsMarkView(frame: NSRect(x: 0, y: 0, width: 260, height: 28))
        mark.appearance = NSAppearance(named: .aqua)

        var markColorApplies = 0
        mark.onApplyColors = { markColorApplies += 1 }
        var labelMeasures = 0
        mark.button.measureLabel = { label in
            labelMeasures += 1
            return (ceil(label.naturalSize.width), ceil(label.intrinsicContentSize.height))
        }
        var layerApplies = 0
        mark.button.onApplyLayer = { layerApplies += 1 }

        mark.show(line: "Experiment on · #43543", help: "Customize PR", turnOff: "Turn Off")

        DensityTokens.$scoped.withValue(compact) {
            mark.viewDidChangeEffectiveAppearance()
            let baselineMarkApplies = markColorApplies

            // Repeat appearance/window notifications at same appearance hit mark color cache.
            mark.viewDidChangeEffectiveAppearance()
            mark.viewDidMoveToWindow()
            #expect(markColorApplies == baselineMarkApplies)

            // Appearance flip invalidates mark color cache.
            mark.appearance = NSAppearance(named: .darkAqua)
            mark.viewDidChangeEffectiveAppearance()
            #expect(markColorApplies == baselineMarkApplies + 1)

            // fittingWidth + layout share one cached label measurement at unchanged title + font.
            let w1 = mark.button.fittingWidth
            mark.button.frame = NSRect(x: 0, y: 0, width: w1, height: QuietTextButton.height)
            mark.button.layout()
            let w2 = mark.button.fittingWidth
            #expect(labelMeasures == 1)
            #expect(w1 == w2)

            // Repeat configure with identical title keeps cached measurement.
            mark.button.configure(title: "Turn Off")
            _ = mark.button.fittingWidth
            #expect(labelMeasures == 1)

            // New title invalidates cached measurement.
            mark.button.configure(title: "Disable")
            _ = mark.button.fittingWidth
            #expect(labelMeasures == 2)

            // QuietTextButton updateLayer skips redundant color writes at unchanged appearance.
            mark.button.appearance = NSAppearance(named: .aqua)
            mark.button.updateLayer()
            let baselineLayerApplies = layerApplies
            mark.button.updateLayer()
            #expect(layerApplies == baselineLayerApplies)

            mark.button.appearance = NSAppearance(named: .darkAqua)
            mark.button.updateLayer()
            #expect(layerApplies == baselineLayerApplies + 1)
        }

        // Density/font change invalidates cached QuietTextButton metrics.
        let beforeRoomyMeasures = labelMeasures
        DensityTokens.$scoped.withValue(roomy) {
            _ = mark.button.fittingWidth
        }
        #expect(labelMeasures == beforeRoomyMeasures + 1)
    }
}
