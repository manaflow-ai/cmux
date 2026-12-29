import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor
struct TooltipContentViewCacheTests {
    @Test func skipsRedundantSetPaintAndLayoutWhenInputsUnchanged() {
        let view = TooltipContentView(frame: NSRect(x: 0, y: 0, width: 180, height: 24))
        let inkLight = NSColor(srgbRed: 0.1, green: 0.1, blue: 0.1, alpha: 1)
        let hintLight = NSColor(srgbRed: 0.4, green: 0.4, blue: 0.4, alpha: 1)
        let inkDark = NSColor(srgbRed: 0.92, green: 0.92, blue: 0.95, alpha: 1)
        let hintDark = NSColor(srgbRed: 0.65, green: 0.65, blue: 0.7, alpha: 1)

        view.set(text: "New Tab", shortcut: "⌘T")
        #expect(view.setApplyCount == 1)

        view.set(text: "New Tab", shortcut: "⌘T")
        #expect(view.setApplyCount == 1)

        view.paint(ink: inkLight, hint: hintLight)
        #expect(view.paintApplyCount == 1)

        view.paint(ink: inkLight, hint: hintLight)
        #expect(view.paintApplyCount == 1)

        view.layout()
        #expect(view.layoutApplyCount == 1)

        view.layout()
        #expect(view.layoutApplyCount == 1)

        view.paint(ink: inkDark, hint: hintDark)
        #expect(view.paintApplyCount == 2)

        view.set(text: "Close Tab", shortcut: "⌘W")
        #expect(view.setApplyCount == 2)

        view.paint(ink: inkDark, hint: hintDark)
        #expect(view.paintApplyCount == 3)

        view.layout()
        #expect(view.layoutApplyCount == 2)
    }
}
