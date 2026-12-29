import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

@MainActor
@Suite struct SidebarAnswerButtonsCacheTests {
    @Test func answerButtonCachesLabelMeasurementsAndThemeInkAcrossLayoutAndRedraws() {
        _ = NSApplication.shared
        let buttons = SidebarAnswerButtons(frame: NSRect(x: 0, y: 0, width: 160, height: 28))
        let allow = buttons.allow
        allow.appearance = NSAppearance(named: .aqua)

        var labelMeasures = 0
        allow.measureLabels = { title, key in
            labelMeasures += 1
            return (title.naturalSize, key.naturalSize)
        }
        var inkApplies = 0
        allow.onApplyInk = { inkApplies += 1 }

        // naturalWidth, naturalHeight, and layout() share one cached label measurement.
        _ = buttons.naturalWidth
        _ = buttons.naturalHeight
        buttons.layout()
        allow.layout()
        #expect(labelMeasures == 1)

        // updateLayer skips redundant ink writes at unchanged appearance.
        allow.updateLayer()
        #expect(inkApplies == 1)
        allow.updateLayer()
        #expect(inkApplies == 1)

        // Appearance flip invalidates ink cache and re-applies label colors.
        allow.appearance = NSAppearance(named: .darkAqua)
        allow.updateLayer()
        #expect(inkApplies == 2)
    }
}
