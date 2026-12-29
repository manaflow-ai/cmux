import AppKit
@testable import CmuxNextMacScreen
import Testing

@MainActor
@Suite
struct MacScreenSwitchCacheTests {
    @Test func layoutAndColorApplySkipRedundantTransactions() {
        let toggle = MacScreenSwitch(id: "mac.toggle", label: "Enable")
        #expect(toggle.stateApplyCount == 1)

        toggle.layout()
        toggle.layout()
        #expect(toggle.stateApplyCount == 1)

        var light = MacScreenColors()
        light.isDark = false
        light.focus = NSColor(srgbRed: 0.1, green: 0.4, blue: 0.9, alpha: 1)
        toggle.apply(light)
        let afterLight = toggle.stateApplyCount
        toggle.apply(light)
        toggle.layout()
        #expect(toggle.stateApplyCount == afterLight)

        toggle.isOn = true
        #expect(toggle.stateApplyCount == afterLight + 1)

        var dark = light
        dark.isDark = true
        dark.focus = NSColor(srgbRed: 0.9, green: 0.5, blue: 0.1, alpha: 1)
        toggle.apply(dark)
        #expect(toggle.stateApplyCount == afterLight + 2)
    }
}
