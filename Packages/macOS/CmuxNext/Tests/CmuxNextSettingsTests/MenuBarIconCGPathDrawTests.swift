import AppKit
import CmuxNextSettings
import Testing

/// Verifies ``MenuBarIcon`` renders unbadged, badged, and Computer Use template images cleanly via
/// precomputed ``CGPath``s and direct ``CGContext`` ellipses.
@MainActor @Suite struct MenuBarIconCGPathDrawTests {
    @Test func rendersUnbadgedBadgedAndComputerUseIcons() throws {
        let icon = MenuBarIcon()
        for image in [icon.image(badged: false), icon.image(badged: true), icon.computerUseImage()] {
            #expect(image.isTemplate)
            #expect(image.size == MenuBarIcon.size)
            let cg = try #require(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
            #expect(cg.width > 0 && cg.height > 0)
        }
    }
}
