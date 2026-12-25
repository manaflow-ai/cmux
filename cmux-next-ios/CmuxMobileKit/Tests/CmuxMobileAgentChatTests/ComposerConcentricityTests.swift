#if os(iOS)
import CoreGraphics
import SwiftUI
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
        #expect(same(glyph.cardRadius, glyph.circle / 2 + glyph.sendGap))
        // One corner for the capsule at rest and the card with a draft.
        #expect(same(glyph.cardRadius, (glyph.target + 2 * ChatComposerMetrics.edge) / 2))
        #expect(same(glyph.attachmentRadius, glyph.cardRadius - ChatComposerMetrics.attachmentInset))
    }

    @Test func defaultSizeMatchesTheMeasures() {
        let glyph = ComposerGlyphs(scale: 1)
        #expect(same(glyph.sendGap, 7))
        #expect(same(glyph.cardRadius, 23))
        #expect(same(glyph.attachmentRadius, 11))
    }

    /// The bar keeps its default height at every standard text size (it grew to 50 to 58 pt above
    /// Large); only accessibility sizes grow it.
    @Test(arguments: [DynamicTypeSize.xSmall, .large, .xLarge, .xxLarge, .xxxLarge])
    func standardSizesKeepTheDefaultBar(size: DynamicTypeSize) {
        let glyph = ComposerGlyphs(typeSize: size, scaled: 1.35)
        #expect(same(glyph.circle, 32))
        #expect(same(glyph.target + 2 * ChatComposerMetrics.edge, ChatComposerMetrics.restHeight))
    }

    @Test func accessibilitySizesGrowTheBar() {
        let glyph = ComposerGlyphs(typeSize: .accessibility3, scaled: 1.6)
        #expect(glyph.circle > 32)
        #expect(glyph.target > ChatComposerMetrics.target)
    }

    /// Aziz, 2026-12-21: the margins around the model and effort labels felt off (26 pt from + to
    /// the model, 29 pt from the model to the effort, against 7 pt between each icon and its word).
    /// Then (the same day) they should match the inline composer's: the model 19.5 pt after +, the
    /// effort 10 pt after the model, as its quieter second word.
    @Test func pickerLabelsSitAsTheInlineComposers() {
        let glyph = ComposerGlyphs(scale: 1)
        let chipPadding: CGFloat = 4
        let plusToModel = (glyph.target - ChatComposerMetrics.plusSize) / 2 + 8 + ComposerChip.plusGap + chipPadding
        let modelToEffort = chipPadding + ComposerChip.spacing + chipPadding
        #expect(same(plusToModel, 19.5), "+ to the model: \(plusToModel)")
        #expect(same(modelToEffort, 10), "the model to the effort: \(modelToEffort)")
    }

    /// Equal to a hundredth of a point: the simulator run reported "23.0 == 23.0" failing on exact
    /// CGFloat equality.
    private func same(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 0.01 }
}
#endif
