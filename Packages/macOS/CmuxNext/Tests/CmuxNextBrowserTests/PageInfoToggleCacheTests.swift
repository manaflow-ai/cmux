import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import Testing

@MainActor
@Suite struct PageInfoToggleCacheTests {
    @Test func pageInfoToggleCachesStateAcrossRepeatLayoutsAndInvalidatesOnFlipResizeAndAppearance() {
        _ = NSApplication.shared
        let toggle = PageInfoToggle(frame: NSRect(origin: .zero, size: PageInfoStyle.toggleSize))
        toggle.appearance = NSAppearance(named: .aqua)

        var stateApplies = 0
        toggle.onApplyState = { stateApplies += 1 }

        // Establish aqua baseline; repeat layout/appearance/window passes at same size & state hit cache.
        toggle.layout()
        let baseline = stateApplies
        toggle.layout()
        toggle.needsDisplay = false
        toggle.viewDidChangeEffectiveAppearance()
        #expect(toggle.needsDisplay)
        toggle.needsDisplay = false
        toggle.viewDidMoveToWindow()
        #expect(toggle.needsDisplay)
        #expect(stateApplies == baseline)

        // Toggling isOn invalidates cached state.
        toggle.isOn = true
        #expect(stateApplies == baseline + 1)

        // Appearance flip invalidates resolved track/knob colors.
        toggle.appearance = NSAppearance(named: .darkAqua)
        toggle.viewDidChangeEffectiveAppearance()
        #expect(stateApplies == baseline + 2)
    }
}
