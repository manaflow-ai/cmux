import AppKit
@testable import CmuxNextAgentPane
import Testing

@MainActor @Suite("UIPointerHighlightView path caches")
struct UIPointerHighlightPathCacheTests {
    @Test("reuses frame and pill NSBezierPaths for unchanged look and rect and invalidates on change")
    func cachesFrameAndPillPaths() {
        let view = UIPointerHighlightView(frame: NSRect(x: 0, y: 0, width: 240, height: 120))
        let box = NSRect(x: 10, y: 10, width: 120, height: 40)

        let outline1 = view.framePath(for: .outline, box: box)
        let outline2 = view.framePath(for: .outline, box: box)
        #expect(outline2 === outline1)
        #expect(outline1.lineWidth == 2)

        let brackets = view.framePath(for: .brackets, box: box)
        #expect(brackets !== outline1)
        #expect(brackets.lineWidth == 2.5)

        let filled = view.framePath(for: .filled, box: box)
        #expect(filled !== brackets)

        let pillRect = NSRect(x: 10, y: 52, width: 88, height: UIPointerHighlightView.chipHeight)
        let pill1 = view.pillPath(for: pillRect)
        let pill2 = view.pillPath(for: pillRect)
        #expect(pill2 === pill1)

        let pillMoved = view.pillPath(for: NSRect(x: 24, y: 52, width: 88, height: UIPointerHighlightView.chipHeight))
        #expect(pillMoved !== pill1)
    }
}
