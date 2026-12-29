import AppKit
@testable import CmuxNextBrowser
import Testing

@Suite("ExtensionCrashIndicator cache")
@MainActor
struct ExtensionCrashIndicatorCacheTests {
    @Test func avoidsEagerButtonAllocationWhenEmptyAndDeduplicatesLabelUpdates() {
        let indicator = ExtensionCrashIndicator()
        let slot = NSStackView()
        let puzzle = NSView()
        slot.addArrangedSubview(puzzle)

        var iconUpdates = 0
        indicator.onSetIcon = { iconUpdates += 1 }

        indicator.apply(crashedNames: [], in: slot, before: puzzle)
        #expect(!indicator.buttonCreated)
        #expect(iconUpdates == 0)

        indicator.apply(crashedNames: ["uBlock"], in: slot, before: puzzle)
        #expect(indicator.buttonCreated)
        #expect(iconUpdates == 1)
        #expect(slot.arrangedSubviews.first === indicator.button)

        indicator.apply(crashedNames: ["uBlock"], in: slot, before: puzzle)
        #expect(iconUpdates == 1)

        indicator.apply(crashedNames: ["uBlock", "1Password"], in: slot, before: puzzle)
        #expect(iconUpdates == 2)

        indicator.apply(crashedNames: [], in: slot, before: puzzle)
        #expect(!slot.arrangedSubviews.contains(indicator.button))
    }
}
