import AppKit
@testable import CmuxNextBrowser
import Testing

@MainActor @Suite struct BrowserSectionOverlayViewCacheTests {
    @Test func skipsRedrawsWhenDragLeavesSelectionRectUnchanged() {
        _ = NSApplication.shared
        let view = BrowserSectionOverlayView(size: CGSize(width: 200, height: 150))
        var redraws = 0
        view.onRequestRedraw = { redraws += 1 }

        view.beginDrag(at: NSPoint(x: 20, y: 20))
        #expect(redraws == 1)

        // Sub-threshold drag keeps selection.rect == nil -> no redundant redraw.
        view.updateDrag(to: NSPoint(x: 21, y: 21))
        #expect(redraws == 1)

        // Dragging past minimum side produces a non-nil rect -> redraws once.
        view.updateDrag(to: NSPoint(x: 80, y: 90))
        #expect(redraws == 2)

        // Duplicate point produces identical rect -> skips redraw.
        view.updateDrag(to: NSPoint(x: 80, y: 90))
        #expect(redraws == 2)

        // Clamping beyond bounds to the same edge skips subsequent redraws.
        view.updateDrag(to: NSPoint(x: 300, y: 300))
        #expect(redraws == 3)
        view.updateDrag(to: NSPoint(x: 350, y: 400))
        #expect(redraws == 3)
    }
}
