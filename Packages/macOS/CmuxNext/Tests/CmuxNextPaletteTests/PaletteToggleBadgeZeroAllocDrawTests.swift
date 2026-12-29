import AppKit
@testable import CmuxNextPalette
import Testing

/// Verifies ``PaletteToggleBadgeView`` draws dot and pill styles via CoreGraphics for both states
/// and clamps narrow bounds without trapping.
@MainActor @Suite struct PaletteToggleBadgeZeroAllocDrawTests {
    @Test func drawsDotAndPillStylesAcrossStatesAndNarrowBounds() throws {
        let badge = PaletteToggleBadgeView()
        for style: PaletteToggleStyle in [.stateWordDot, .wordPill] {
            badge.style = style
            for isOn in [false, true] {
                badge.isOn = isOn
                badge.frame = NSRect(origin: .zero, size: badge.intrinsicContentSize)
                let rep = try #require(badge.bitmapImageRepForCachingDisplay(in: badge.bounds))
                badge.cacheDisplay(in: badge.bounds, to: rep)
                #expect(rep.pixelsWide > 0 && rep.pixelsHigh > 0)
            }
        }
        badge.style = .wordPill
        badge.isOn = true
        badge.frame = NSRect(x: 0, y: 0, width: 4, height: 18)
        let narrowRep = try #require(badge.bitmapImageRepForCachingDisplay(in: badge.bounds))
        badge.cacheDisplay(in: badge.bounds, to: narrowRep)
        #expect(narrowRep.pixelsWide > 0)
    }
}
