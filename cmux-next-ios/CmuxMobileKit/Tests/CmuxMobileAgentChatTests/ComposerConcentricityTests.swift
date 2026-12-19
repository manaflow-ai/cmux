import Testing
@testable import CmuxMobileAgentChat

/// The composer card's corner is concentric with Send's circle at every text size, with equal
/// gaps to the side and the bottom (Aziz, 2026-12-18: a 20 pt corner around a circle 7 pt in
/// drew the card's curve 3 pt tighter than the circle's).
@Suite struct ComposerConcentricityTests {
    @Test(arguments: [1.0, 1.1, 1.2, 1.3, 1.4, 2.0])
    func cardCornerIsConcentricWithSend(scale: Double) {
        let glyph = ComposerGlyphs(scale: scale)
        // The circle's centre is `sendGap + circle / 2` in from both edges; a concentric corner
        // has its centre there too.
        #expect(glyph.cardRadius == glyph.circle / 2 + glyph.sendGap)
        // One corner for the capsule at rest and the card with a draft.
        #expect(glyph.cardRadius == (glyph.target + 2 * ChatComposerMetrics.edge) / 2)
        #expect(glyph.attachmentRadius == glyph.cardRadius - ChatComposerMetrics.attachmentInset)
    }

    @Test func defaultSizeMatchesTheMeasures() {
        let glyph = ComposerGlyphs(scale: 1)
        #expect(glyph.sendGap == 7)
        #expect(glyph.cardRadius == 23)
        #expect(glyph.attachmentRadius == 11)
    }
}
