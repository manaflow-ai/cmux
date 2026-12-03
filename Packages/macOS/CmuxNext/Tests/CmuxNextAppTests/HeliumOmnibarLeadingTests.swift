@testable import CmuxNextBrowser
import CmuxNextDesign
import CoreGraphics
import Testing

@MainActor @Suite(.serialized) struct HeliumOmnibarLeadingTests {
    @Test(arguments: DensityPreset.allCases)
    func everyDensityKeepsDefaultsColumn(preset: DensityPreset) {
        DensityTokens.$scoped.withValue(preset.tokens) {
            let t = CGFloat(preset.omnibarScaleFactor) // Default's omnibar is Compact's
            func half(_ value: CGFloat) -> CGFloat { (value * 2).rounded() / 2 }
            // Default's bar is Chrome 156's: the icon at 5 in a 24 pt decoration, the text 8 after it.
            let chrome = preset == .cozy
            let bar = chrome ? 34 : half(28 / 0.9 * t), edge = half(2 * t)
            let chip = chrome ? 24 : min(half(25 * t), bar - 2 * edge)
            let leading = chrome ? 5 : half(2 * t), gap = chrome ? 8 : half(5 * t)
            #expect(OmnibarStyle.barHeight == bar)
            #expect(OmnibarStyle.chipLeading == leading)
            #expect(OmnibarStyle.chipSize == chip)
            #expect(OmnibarStyle.textLeading == gap)
            #expect(OmnibarStyle.textOrigin == leading + chip + gap)
            #expect(OmnibarStyle.buttonSpacing == half(3 * t))
            #expect(OmnibarStyle.barMargin == 2 * half(3 * t))
            #expect(OmnibarStyle.edgeInset == edge)
        }
    }
}
