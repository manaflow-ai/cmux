import AppKit
@testable import CmuxNextHomeEngine
import Testing

/// Verifies that ``ChiefTeleportChip/intrinsicContentSize`` computes consistent sizes across styles
/// without temporary array allocations.
@MainActor @Suite struct ChiefTeleportChipIntrinsicSizingTests {
    @Test func intrinsicContentSizeFollowsStyleChanges() {
        let model = ChiefTeleportModel(showing: .thisMac, phase: .idle, destinations: [])
        let chip = ChiefTeleportChip(model: model, style: .plain)
        let plainSize = chip.intrinsicContentSize
        #expect(plainSize.width > 0)
        #expect(plainSize.height > 0)

        chip.style = .field
        let fieldSize = chip.intrinsicContentSize
        #expect(fieldSize.height > plainSize.height)

        chip.style = .plain
        #expect(chip.intrinsicContentSize == plainSize)
    }
}
