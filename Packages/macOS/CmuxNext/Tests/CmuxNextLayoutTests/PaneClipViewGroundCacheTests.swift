import AppKit
@testable import CmuxNextLayout
import Testing

@MainActor @Suite struct PaneClipViewGroundCacheTests {
    @Test func cachesHeldAndLateGroundAcrossIdenticalCallsAndInvalidatesOnGeometryOrColorChange() {
        _ = NSApplication.shared
        let clip = PaneClipView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        var heldApplies = 0
        var lateApplies = 0
        clip.onApplyHeldGround = { heldApplies += 1 }
        clip.onApplyLateGround = { lateApplies += 1 }

        let dark = NSColor(srgbRed: 0.1, green: 0.1, blue: 0.1, alpha: 1).cgColor
        let light = NSColor(srgbRed: 0.9, green: 0.9, blue: 0.9, alpha: 1).cgColor
        let content = CGRect(x: 0, y: 0, width: 300, height: 120)

        clip.showHeldGround(dark, around: content)
        #expect(heldApplies == 1)
        clip.showHeldGround(dark, around: content)
        #expect(heldApplies == 1)

        // Changing held color invalidates once.
        clip.showHeldGround(light, around: content)
        #expect(heldApplies == 2)
        clip.showHeldGround(light, around: content)
        #expect(heldApplies == 2)

        // Clearing resets cache so re-showing reapplies.
        clip.showHeldGround(nil)
        clip.showHeldGround(light, around: content)
        #expect(heldApplies == 3)

        // Late ground caches identical rect/color and invalidates on change.
        let lateRect = CGRect(x: 0, y: 0, width: 300, height: 200)
        clip.showLateGround(dark, over: lateRect)
        #expect(lateApplies == 1)
        clip.showLateGround(dark, over: lateRect)
        #expect(lateApplies == 1)

        clip.showLateGround(light, over: lateRect)
        #expect(lateApplies == 2)
        clip.showLateGround(nil)
        clip.showLateGround(light, over: lateRect)
        #expect(lateApplies == 3)
    }
}
