import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor
@Suite struct NativePopupRailTabCacheTests {
    @Test func railTabCachesTextMetricsAndRestyleAcrossSizingLayoutAndAppearanceChecks() {
        _ = NSApplication.shared
        let row = NativePopupRow(id: "codex", kind: .action, label: "Codex", monogram: "C")
        let topTab = NativePopupRailTab(row: row, placement: .top)
        topTab.appearance = NSAppearance(named: .aqua)

        var naturalMeasures = 0
        topTab.measureNameNaturalSize = { label in
            naturalMeasures += 1
            return label.naturalSize
        }
        var restyles = 0
        topTab.onRestyle = { restyles += 1 }

        // preferredSize(available:) + layout() share one cached natural size measurement.
        let pref = topTab.preferredSize(available: 180)
        topTab.frame = NSRect(origin: .zero, size: pref)
        topTab.layout()
        _ = topTab.preferredSize(available: 180)
        #expect(naturalMeasures == 1)

        // Repeat same-appearance restyle is skipped; highlight toggle and appearance flip invalidate it.
        topTab.viewDidChangeEffectiveAppearance()
        let baselineRestyles = restyles
        topTab.needsDisplay = false
        topTab.viewDidChangeEffectiveAppearance()
        #expect(restyles == baselineRestyles)
        #expect(topTab.needsDisplay)

        topTab.isHighlighted = true
        #expect(restyles == baselineRestyles + 1)

        topTab.appearance = NSAppearance(named: .darkAqua)
        topTab.viewDidChangeEffectiveAppearance()
        #expect(restyles == baselineRestyles + 2)

        // Wrapped left placement caches textHeight across preferredSize(available:) and layout() at same width.
        let leftTab = NativePopupRailTab(row: row, placement: .left)
        var wrappedMeasures = 0
        leftTab.measureNameHeight = { label, width in
            wrappedMeasures += 1
            label.preferredMaxLayoutWidth = width
            return ceil(label.size(forWidth: width).height)
        }
        let leftSize = leftTab.preferredSize(available: 160)
        leftTab.frame = NSRect(origin: .zero, size: leftSize)
        leftTab.layout()
        #expect(wrappedMeasures == 1)
    }
}
