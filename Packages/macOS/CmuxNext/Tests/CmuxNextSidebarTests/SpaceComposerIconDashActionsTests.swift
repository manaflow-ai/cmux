import AppKit
@testable import CmuxNextSidebar
import QuartzCore
import Testing

@MainActor @Suite struct SpaceComposerIconDashActionsTests {
    @Test func iconDashSuppressesImplicitLayerActions() {
        let composer = SpaceComposerView(frame: NSRect(x: 0, y: 0, width: 280, height: 420))
        composer.layoutSubtreeIfNeeded()
        for key in ["bounds", "position", "path", "strokeColor"] {
            #expect(composer.iconDash.actions?[key] is NSNull, "expected NSNull action entry for \(key)")
            #expect(composer.iconDash.action(forKey: key) == nil, "expected nil resolved action for \(key)")
        }
    }
}
