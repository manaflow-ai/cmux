import AppKit
@testable import CmuxNextOnboarding
import Testing

@MainActor @Suite struct VisitCoachmarkCardNSViewCacheTests {
    @Test func cachesNudgeStateAndLayoutPasses() {
        let card = VisitCoachmarkCardNSView(frame: NSRect(x: 0, y: 0, width: 420, height: 92), onQuickFill: {})
        var nudgeWrites = 0
        var layoutPasses = 0
        card.onSetNudged = { nudgeWrites += 1 }
        card.onLayoutPass = { layoutPasses += 1 }

        // Default nudged state is false; repeating false is a no-op.
        card.setNudged(false)
        #expect(nudgeWrites == 0)

        card.setNudged(true)
        card.setNudged(true)
        #expect(nudgeWrites == 1)

        card.layout()
        card.layout()
        #expect(layoutPasses == 1)

        card.frame = NSRect(x: 0, y: 0, width: 460, height: 92)
        card.layout()
        card.layout()
        #expect(layoutPasses == 2)
    }
}
