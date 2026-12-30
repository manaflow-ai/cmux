import AppKit
@testable import CmuxNextSidebar
import Testing

@MainActor @Suite struct SidebarLiftCapFastPathTests {
    @Test func disablesImplicitMaskActionsAndCachesPlacedFrame() {
        let cap = SidebarLiftCap(full: 400, fade: 36)
        #expect(cap.mask.actions?["frame"] is NSNull)
        #expect(cap.mask.actions?["position"] is NSNull)

        cap.place(height: 180, width: 220, animated: false)
        let expected = cap.frame(height: 180, width: 220)
        #expect(cap.appliedFrame == expected)
        #expect(cap.mask.frame == expected)

        // Steady-state repeat preserves appliedFrame cleanly.
        cap.place(height: 180, width: 220, animated: false)
        #expect(cap.appliedFrame == expected)
        #expect(cap.mask.frame == expected)

        // Resizing updates appliedFrame and mask.frame.
        cap.place(height: 240, width: 260, animated: false)
        let resized = cap.frame(height: 240, width: 260)
        #expect(cap.appliedFrame == resized)
        #expect(cap.mask.frame == resized)
    }
}
