import AppKit
@testable import CmuxNextAgentPane
import Testing

@MainActor
struct UIPointerHighlightViewCacheTests {
    @Test func skipsRedundantShowAndRedrawUntilElementLookOrFrameChanges() {
        let view = UIPointerHighlightView(frame: .zero)
        let elementA = UIPointerNativeElement(
            kind: .tab,
            title: "notes.md",
            identifier: "tab.1",
            frame: NSRect(x: 20, y: 20, width: 120, height: 28),
            role: nil,
            viewType: "NSView"
        )
        let elementB = UIPointerNativeElement(
            kind: .tab,
            title: "plan.md",
            identifier: "tab.2",
            frame: NSRect(x: 20, y: 20, width: 120, height: 28),
            role: nil,
            viewType: "NSView"
        )
        let overlayRect = NSRect(x: 16, y: 16, width: 180, height: 60)

        view.show(elementA, look: .outline, outlineIn: overlayRect, around: elementA.frame)
        #expect(view.showApplyCount == 1)
        #expect(view.frame.size == overlayRect.size)

        view.show(elementA, look: .outline, outlineIn: overlayRect, around: elementA.frame)
        #expect(view.showApplyCount == 1)

        view.show(elementA, look: .brackets, outlineIn: overlayRect, around: elementA.frame)
        #expect(view.showApplyCount == 2)

        view.show(elementB, look: .brackets, outlineIn: overlayRect, around: elementB.frame)
        #expect(view.showApplyCount == 3)

        let widerRect = NSRect(x: 16, y: 16, width: 220, height: 60)
        view.show(elementB, look: .brackets, outlineIn: widerRect, around: elementB.frame)
        #expect(view.showApplyCount == 4)
        #expect(view.frame.size == widerRect.size)
    }
}
