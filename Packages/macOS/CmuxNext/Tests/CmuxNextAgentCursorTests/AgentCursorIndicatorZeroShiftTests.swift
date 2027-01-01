import Foundation
import QuartzCore
import Testing
@testable import CmuxNextAgentCursor

@MainActor
struct AgentCursorIndicatorZeroShiftTests {
    @Test func indicatorDisablesImplicitActionsWhenMovingAndTogglingVisibility() throws {
        let cursor = AgentCursorLayer(name: "Claude")
        let actions = try #require(cursor.indicator.actions)

        for key in ["position", "hidden", "bounds", "path"] {
            #expect(actions[key] is NSNull, "Expected \(key) implicit CA action to be disabled on indicator")
        }

        cursor.showsIndicator = true
        cursor.placeIndicator(at: CGPoint(x: 120, y: 80))

        #expect(!cursor.indicator.isHidden)
        #expect(cursor.indicator.position == CGPoint(x: 120, y: 80))
        #expect((cursor.indicator.animationKeys() ?? []).isEmpty)
    }
}
