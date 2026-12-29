import AppKit
@testable import CmuxNextTabs
import Testing

@MainActor
struct PaneTypeMenuButtonColorFastPathTests {
    @Test func cachesAppliedColorsAcrossRepeatedLayoutsAndUpdatesOnStateChange() {
        let button = PaneTypeMenuButton(frame: NSRect(x: 0, y: 0, width: 20, height: 24))
        button.style = .split
        button.layoutSubtreeIfNeeded()
        let rest = button.appliedColors
        #expect(rest != nil)

        button.needsLayout = true
        button.layoutSubtreeIfNeeded()
        #expect(button.appliedColors == rest)

        button.isHighlighted = false
        #expect(button.appliedColors == rest)

        button.stripHovered = true
        #expect(button.appliedColors != nil)
        #expect(button.appliedColors != rest)

        button.stripHovered = false
        #expect(button.appliedColors == rest)
    }
}
