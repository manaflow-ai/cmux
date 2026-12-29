import AppKit
@testable import CmuxNextFloating
import CmuxNextTestSupport
import Testing

@MainActor @Suite(.serialized, .closesItsWindows) struct QuickComposerPanelCacheTests {
    @Test func skipsRedundantPlacementFrameWritesAndFirstResponderChurn() {
        _ = NSApplication.shared
        let panel = QuickComposerPanel()
        defer {
            panel.dismiss()
            panel.close()
        }

        let targetA = CGRect(x: 160, y: 240, width: 680, height: 220)
        panel.applyPlacementFrame(targetA)
        #expect(panel.frameWriteCount == 1)

        // Reapplying the exact same frame is a no-op.
        panel.applyPlacementFrame(targetA)
        #expect(panel.frameWriteCount == 1)

        // External move (drift) invalidates and restores the requested placement.
        panel.setFrameOrigin(NSPoint(x: 200, y: 240))
        panel.applyPlacementFrame(targetA)
        #expect(panel.frameWriteCount == 2)

        // Re-presenting with the same already-focused control avoids redundant makeFirstResponder calls.
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 680, height: 220))
        let focus = NSTextField(frame: NSRect(x: 12, y: 12, width: 200, height: 24))
        content.addSubview(focus)
        panel.present(content, focus: focus)
        let afterFirst = panel.firstResponderWriteCount
        panel.present(content, focus: focus)
        #expect(panel.firstResponderWriteCount == afterFirst)
    }
}
