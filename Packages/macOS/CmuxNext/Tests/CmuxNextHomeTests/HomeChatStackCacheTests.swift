import AppKit
@testable import CmuxNextHome
import Testing

@MainActor
@Suite(.serialized)
struct HomeChatStackCacheTests {
    @Test func showSkipsRedundantMutationsAndRecoversFromExternalDrift() {
        let column = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 600))
        let stack = HomeChatStack<String, NSView>(column: column)
        var made = 0

        let a = stack.show("a") { made += 1; return NSView() }
        #expect(made == 1)
        #expect(stack.applyCount == 1)
        #expect(a.frame == column.bounds)

        // Repeat show of the current top chat at unchanged bounds is a fast-path hit.
        let aAgain = stack.show("a") { made += 1; return NSView() }
        #expect(aAgain === a)
        #expect(made == 1)
        #expect(stack.applyCount == 1)

        // External frame drift invalidates the fast path and restores bounds.
        a.frame = .zero
        _ = stack.show("a") { made += 1; return NSView() }
        #expect(stack.applyCount == 2)
        #expect(a.frame == column.bounds)

        // Switching to another chat hides the previous one; repeat show of b hits fast path.
        let b = stack.show("b") { made += 1; return NSView() }
        #expect(made == 2)
        #expect(stack.applyCount == 3)
        #expect(a.isHidden)
        #expect(!b.isHidden)
        _ = stack.show("b") { made += 1; return NSView() }
        #expect(stack.applyCount == 3)

        // External unhide of a background chat invalidates the fast path and hides it again.
        a.isHidden = false
        _ = stack.show("b") { made += 1; return NSView() }
        #expect(stack.applyCount == 4)
        #expect(a.isHidden)
    }
}
