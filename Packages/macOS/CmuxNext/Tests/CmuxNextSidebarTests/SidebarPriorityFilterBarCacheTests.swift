import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

@MainActor
@Suite struct SidebarPriorityFilterBarCacheTests {
    @Test func filterChipCachesLabelMetricsAndStyleAndInvalidatesOnCountDensityAndAppearance() {
        _ = NSApplication.shared
        let compact = DensityPreset.compact.tokens
        let roomy = DensityTokens(id: "roomy-filter-chip-test", name: "Roomy", level: 1.75, spacing: 1.25, fontSize: 18)

        let bar = SidebarPriorityFilterBarView(frame: NSRect(x: 0, y: 0, width: 280, height: SidebarPriorityFilterBarView.height))
        let waiting = bar.chips[1]
        waiting.appearance = NSAppearance(named: .aqua)

        var labelMeasures = 0
        waiting.measureLabels = { name, count in
            labelMeasures += 1
            return (name.naturalSize, count.naturalSize)
        }
        var styleApplies = 0
        waiting.onApplyStyle = { styleApplies += 1 }

        DensityTokens.$scoped.withValue(compact) {
            // naturalWidth + layout share one cached label measurement.
            let w1 = waiting.naturalWidth
            waiting.frame = NSRect(x: 0, y: 0, width: w1, height: 22)
            waiting.layout()
            _ = waiting.naturalWidth
            #expect(labelMeasures == 1)

            // Identical configure is a no-op (does not invalidate layout or measurements).
            waiting.needsLayout = false
            waiting.configure(count: 0, selected: false)
            #expect(!waiting.needsLayout)
            _ = waiting.naturalWidth
            #expect(labelMeasures == 1)

            // Selection-only toggle does not invalidate text measurement cache.
            waiting.configure(count: 0, selected: true)
            _ = waiting.naturalWidth
            #expect(labelMeasures == 1)

            // Count change invalidates text measurement cache.
            waiting.configure(count: 3, selected: true)
            _ = waiting.naturalWidth
            #expect(labelMeasures == 2)

            // updateLayer skips redundant ink/border writes at unchanged appearance; appearance flip repaints.
            waiting.updateLayer()
            #expect(styleApplies == 1)
            waiting.needsDisplay = false
            waiting.viewDidChangeEffectiveAppearance()
            #expect(waiting.needsDisplay)
            waiting.updateLayer()
            #expect(styleApplies == 1)

            waiting.appearance = NSAppearance(named: .darkAqua)
            waiting.viewDidChangeEffectiveAppearance()
            waiting.updateLayer()
            #expect(styleApplies == 2)
        }

        // Density/font change invalidates cached label measurements.
        let beforeRoomy = labelMeasures
        DensityTokens.$scoped.withValue(roomy) {
            _ = waiting.naturalWidth
        }
        #expect(labelMeasures == beforeRoomy + 1)
    }
}
