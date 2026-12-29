import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import Testing

@MainActor
@Suite struct OmnibarZoomButtonCacheTests {
    @Test func zoomButtonCachesTextColorAndFillAcrossRedrawsAndInvalidatesOnMenuOrAppearanceChange() {
        _ = NSApplication.shared
        let button = OmnibarZoomButton(frame: NSRect(x: 0, y: 0, width: 48, height: 20))
        button.appearance = NSAppearance(named: .aqua)
        button.setZoom(1.25)

        var textColorApplies = 0
        button.onApplyTextColor = { textColorApplies += 1 }
        var fillPaints = 0
        button.onPaintFill = { fillPaints += 1 }

        // Establish aqua baseline; repeat appearance/window/updateLayer passes hit both caches.
        button.viewDidChangeEffectiveAppearance()
        button.updateLayer()
        let baselineTextApplies = textColorApplies
        #expect(fillPaints == 1)

        button.viewDidChangeEffectiveAppearance()
        button.viewDidMoveToWindow()
        button.updateLayer()
        #expect(textColorApplies == baselineTextApplies)
        #expect(fillPaints == 1)

        // Opening menu changes fill without re-applying unchanged text color.
        button.isMenuOpen = true
        #expect(fillPaints == 2)
        button.updateLayer()
        #expect(textColorApplies == baselineTextApplies)
        #expect(fillPaints == 2)

        // Appearance flip marks needsDisplay and invalidates both caches.
        button.appearance = NSAppearance(named: .darkAqua)
        button.needsDisplay = false
        button.viewDidChangeEffectiveAppearance()
        #expect(button.needsDisplay)
        button.updateLayer()
        #expect(textColorApplies == baselineTextApplies + 1)
        #expect(fillPaints == 3)

        // AddressBarView.repaintInk() invokes zoomButton.repaintInk() without viewDidChangeEffectiveAppearance().
        let beforeRepaintInk = textColorApplies
        button.appearance = NSAppearance(named: .aqua)
        button.needsDisplay = false
        button.repaintInk()
        #expect(button.needsDisplay)
        #expect(textColorApplies == beforeRepaintInk + 1)
        button.repaintInk()
        #expect(textColorApplies == beforeRepaintInk + 1)
    }
}
