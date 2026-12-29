import AppKit
@testable import CmuxNextBrowser
import Testing

/// Verifies that ``FocusModeBadgeView/show(armed:)`` guards repeated calls with the same state and updates
/// cleanly on state transitions.
@MainActor @Suite struct FocusModeBadgeGuardTests {
    @Test func showArmedGuardsRepeatStateAndUpdatesOnToggle() {
        let badge = FocusModeBadgeView(frame: .zero)
        #expect(badge.isArmed == false)
        let activeText = badge.shownText
        #expect(!activeText.isEmpty)
        #expect(badge.shownTextColor != nil)

        badge.show(armed: false)
        #expect(badge.isArmed == false)
        #expect(badge.shownText == activeText)

        badge.show(armed: true)
        #expect(badge.isArmed == true)
        #expect(badge.shownText != activeText)

        badge.show(armed: false)
        #expect(badge.isArmed == false)
        #expect(badge.shownText == activeText)
    }
}
