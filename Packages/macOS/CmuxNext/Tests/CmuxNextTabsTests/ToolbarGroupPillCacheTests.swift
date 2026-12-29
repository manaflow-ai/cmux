import AppKit
import CmuxNextDesign
@testable import CmuxNextTabs
import Testing

@MainActor
@Suite struct ToolbarGroupPillCacheTests {
    @Test func toolbarGroupPillCachesLayerColorsAcrossRedrawsAndInvalidatesOnStyleAndAppearanceChange() {
        _ = NSApplication.shared
        let pill = ToolbarGroupPill(frame: NSRect(x: 0, y: 0, width: 96, height: 28))
        pill.appearance = NSAppearance(named: .aqua)

        var layerApplies = 0
        pill.onApplyLayer = { layerApplies += 1 }

        pill.style = .grouped
        pill.updateLayer()
        #expect(layerApplies == 1)

        // Repeat updateLayer at same style + appearance hits cache.
        pill.updateLayer()
        #expect(layerApplies == 1)

        // Changing style invalidates cache.
        pill.style = .glass
        pill.updateLayer()
        #expect(layerApplies == 2)

        // Appearance flip sets needsDisplay and invalidates resolved colors.
        pill.appearance = NSAppearance(named: .darkAqua)
        pill.needsDisplay = false
        pill.viewDidChangeEffectiveAppearance()
        #expect(pill.needsDisplay)
        pill.updateLayer()
        #expect(layerApplies == 3)

        // viewDidMoveToWindow sets needsDisplay so workspace theme scope changes repaint cleanly.
        pill.needsDisplay = false
        pill.viewDidMoveToWindow()
        #expect(pill.needsDisplay)
    }
}
