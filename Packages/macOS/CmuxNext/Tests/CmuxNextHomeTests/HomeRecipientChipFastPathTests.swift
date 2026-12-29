import AppKit
@testable import CmuxNextHome
import Testing

@MainActor @Suite struct HomeRecipientChipFastPathTests {
    @Test func recipientChipCachesIntrinsicSizeAcrossPreferredWidthAndLayout() throws {
        let chip = HomeRecipientChip(token: HomeRecipientToken(text: "Chief · Main", recipient: nil))
        let width1 = chip.preferredWidth
        let cache1 = try #require(chip.cachedIntrinsicSize)
        #expect(chip.preferredWidth == width1)
        #expect(chip.cachedIntrinsicSize?.key == cache1.key)

        chip.frame = NSRect(x: 0, y: 0, width: width1, height: HomeRecipientChip.height)
        chip.layout()
        #expect(chip.cachedIntrinsicSize?.key == cache1.key)
        #expect(chip.label.frame.width > 0)
    }
}
