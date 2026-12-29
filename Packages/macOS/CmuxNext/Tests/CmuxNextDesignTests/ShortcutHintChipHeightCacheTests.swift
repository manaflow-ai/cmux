import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite("ShortcutHintChipView label height cache")
struct ShortcutHintChipHeightCacheTests {
    @Test("reuses cached label height across repeated layouts and invalidates on text or size change")
    func cachesLabelHeightAcrossLayouts() throws {
        let chip = ShortcutHintChipView()
        chip.text = "⌘1"
        chip.frame = NSRect(origin: .zero, size: chip.fittingSize)
        chip.layoutSubtreeIfNeeded()
        let first = try #require(chip.cachedLabelHeight)

        chip.needsLayout = true
        chip.layoutSubtreeIfNeeded()
        #expect(chip.cachedLabelHeight?.key == first.key)
        #expect(chip.cachedLabelHeight?.height == first.height)

        chip.size = .titlebar
        chip.layoutSubtreeIfNeeded()
        let titlebar = try #require(chip.cachedLabelHeight)
        #expect(titlebar.key != first.key)
    }
}
