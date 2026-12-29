import AppKit
@testable import CmuxNextHomeEngine
import Testing

/// Verifies that ``ChiefTeleportChip`` shares cached label size across ``intrinsicContentSize`` and
/// ``layout()`` and refreshes when its font changes across styles.
@MainActor @Suite struct ChiefTeleportChipLabelMetricsCacheTests {
    @Test func cachesLabelSizeAcrossIntrinsicSizeAndLayoutAndRefreshesOnStyleSwitch() throws {
        let model = ChiefTeleportModel(showing: .thisMac, phase: .idle, destinations: [])
        let chip = ChiefTeleportChip(model: model, style: .plain)

        let plainSize = chip.intrinsicContentSize
        let first = try #require(chip.cachedLabelSize)
        #expect(plainSize.width > 0)

        chip.frame = NSRect(origin: .zero, size: plainSize)
        chip.layoutSubtreeIfNeeded()
        #expect(chip.cachedLabelSize?.key == first.key)
        #expect(chip.cachedLabelSize?.size == first.size)

        chip.style = .field
        let fieldSize = chip.intrinsicContentSize
        let second = try #require(chip.cachedLabelSize)
        #expect(fieldSize.height > plainSize.height)
        #expect(second.key.font != first.key.font)
    }
}
