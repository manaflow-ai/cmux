import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct PlusButtonCacheTests {
    @Test func deduplicatesBackingScaleInvalidationsAndStateAppliesWhileRepairingDrift() {
        _ = NSApplication.shared
        let button = PlusButton(label: "Add")
        button.frame = NSRect(x: 0, y: 0, width: 24, height: 24)
        button.layout()

        // Unchanged backing scale must not repeatedly invalidate layout.
        button.viewDidChangeBackingProperties()
        button.viewDidChangeBackingProperties()
        #expect(button.backingScaleInvalidationCount == 0)

        // First state apply writes; repeat apply with identical state skips look.apply.
        button.applyState(animated: false)
        #expect(button.stateApplyCount == 1)
        button.applyState(animated: false)
        button.applyState(animated: true)
        #expect(button.stateApplyCount == 1)

        // External mutation of look.state is detected and repaired on next applyState.
        button.look.apply(.init(hovering: true, pressed: false), animated: false)
        button.applyState(animated: false)
        #expect(button.stateApplyCount == 2)
        #expect(button.look.state == .init(hovering: false, pressed: false))
    }
}
