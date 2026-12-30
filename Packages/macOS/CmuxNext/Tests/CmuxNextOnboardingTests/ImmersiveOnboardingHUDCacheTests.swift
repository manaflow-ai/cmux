import AppKit
@testable import CmuxNextOnboarding
import Testing

@MainActor
struct ImmersiveOnboardingHUDCacheTests {
    @Test func skipsRedundantHUDLayoutStateAndPointerAppearanceWrites() {
        let hud = KeystrokeHUDNSView(frame: NSRect(x: 0, y: 0, width: 420, height: 120))
        hud.setContent(keys: "⌘ T", label: "New Tab")
        #expect(hud.pillLayoutCount == 1)

        hud.layout()
        #expect(hud.pillLayoutCount == 1)

        hud.setState(visible: true, popped: false, duration: 0)
        #expect(hud.stateApplyCount == 1)

        hud.setState(visible: true, popped: false, duration: 0)
        #expect(hud.stateApplyCount == 1)

        hud.setState(visible: true, popped: true, duration: 0)
        #expect(hud.stateApplyCount == 2)

        let pointer = SidebarClickPointerNSView(frame: NSRect(x: 0, y: 0, width: 640, height: 80))
        #expect(pointer.appearanceApplyCount == 1)

        pointer.layout()
        #expect(pointer.layoutApplyCount == 1)

        pointer.layout()
        #expect(pointer.layoutApplyCount == 1)

        pointer.setStyle(isActive: true, isNudged: false)
        #expect(pointer.appearanceApplyCount == 1)

        pointer.setStyle(isActive: true, isNudged: true)
        #expect(pointer.appearanceApplyCount == 2)

        pointer.setMetrics(sidebarWidth: 260, rowHeight: 32)
        pointer.layout()
        #expect(pointer.layoutApplyCount == 2)
    }
}
