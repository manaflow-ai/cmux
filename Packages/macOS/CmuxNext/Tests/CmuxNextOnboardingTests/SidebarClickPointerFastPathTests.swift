import AppKit
@testable import CmuxNextOnboarding
import Testing

/// Verifies ``KeystrokeHUDNSView`` and ``SidebarClickPointerNSView`` keep stable subview frames
/// across repeated layout passes and guard no-op style updates.
@MainActor @Suite struct SidebarClickPointerFastPathTests {
    @Test func hudAndPointerKeepStableFramesOnRepeatedLayout() {
        let hud = KeystrokeHUDNSView(frame: NSRect(x: 0, y: 0, width: 400, height: 120))
        hud.setContent(keys: "⌘K", label: "Command Palette")
        hud.layout()
        let firstHudFrame = hud.pill.frame
        hud.layout()
        #expect(hud.pill.frame == firstHudFrame)

        let pointer = SidebarClickPointerNSView(frame: NSRect(x: 0, y: 0, width: 500, height: 80))
        pointer.setMetrics(sidebarWidth: 240, rowHeight: 32)
        pointer.layout()
        let firstPillFrame = pointer.pillView.frame
        pointer.layout()
        #expect(pointer.pillView.frame == firstPillFrame)

        // Repeated identical setStyle calls do not perturb layout or border state.
        pointer.setStyle(isActive: false, isNudged: true)
        let borderAfterFirst = pointer.pillView.layer?.borderWidth
        pointer.setStyle(isActive: false, isNudged: true)
        #expect(pointer.pillView.layer?.borderWidth == borderAfterFirst)
    }
}
