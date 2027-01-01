import AppKit
@testable import CmuxNextSidebar
import Testing

@MainActor @Suite struct SidebarUpdateToggleFastPathTests {
    @Test func cachesConfigLayoutAndPaintKeysAcrossSteadyStatePasses() {
        let toggle = SidebarUpdateToggle(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        toggle.fixedLook = .switchControl
        toggle.configure(title: "Automatic Updates", isOn: false, animated: false)
        toggle.layoutSubtreeIfNeeded()
        toggle.updateLayer()

        let firstConfig = toggle.appliedConfigKey
        let firstLayout = toggle.appliedLayoutKey
        let firstPaint = toggle.appliedPaintKey
        #expect(firstConfig?.isOn == false)
        #expect(firstLayout?.isOn == false)
        #expect(firstPaint?.isOn == false)

        // Repeat configure/layout/updateLayer with identical state keeps cached keys.
        toggle.configure(title: "Automatic Updates", isOn: false, animated: false)
        toggle.needsLayout = true
        toggle.layoutSubtreeIfNeeded()
        toggle.updateLayer()
        #expect(toggle.appliedConfigKey == firstConfig)
        #expect(toggle.appliedLayoutKey == firstLayout)
        #expect(toggle.appliedPaintKey == firstPaint)

        // Toggling state invalidates and records updated keys.
        toggle.configure(title: "Automatic Updates", isOn: true, animated: false)
        toggle.layoutSubtreeIfNeeded()
        toggle.updateLayer()
        #expect(toggle.appliedConfigKey != firstConfig)
        #expect(toggle.appliedLayoutKey != firstLayout)
        #expect(toggle.appliedPaintKey != firstPaint)
        #expect(toggle.appliedPaintKey?.isOn == true)

        // Switching look to checkbox updates layout and paint keys cleanly.
        toggle.fixedLook = .checkbox
        toggle.configure(title: "Automatic Updates", isOn: true, animated: false)
        toggle.layoutSubtreeIfNeeded()
        toggle.updateLayer()
        #expect(toggle.appliedLayoutKey?.look == .checkbox)
        #expect(toggle.appliedPaintKey?.look == .checkbox)
    }
}
