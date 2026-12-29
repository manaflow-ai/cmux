import AppKit
@testable import CmuxNextDesign
import QuartzCore
import Testing

@MainActor @Suite struct CmuxToastCountdownRingActionsTests {
    @Test func countdownRingLayersSuppressImplicitLayoutAndColorActions() {
        let view = CmuxToastCountdownRing(duration: .seconds(4))
        view.layoutSubtreeIfNeeded()
        for layer in [view.track, view.ring] {
            for key in ["bounds", "position", "path", "strokeColor"] {
                #expect(layer.actions?[key] is NSNull, "expected NSNull action entry for \(key)")
                #expect(layer.action(forKey: key) == nil, "expected nil resolved action for \(key)")
            }
        }
        // Explicit strokeEnd countdown animation remains unsuppressed.
        #expect(view.ring.actions?["strokeEnd"] == nil)
    }
}
