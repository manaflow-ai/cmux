@testable import CmuxNextDesign
import CmuxNextDesignTokens
import QuartzCore
import Testing

@MainActor
@Suite struct TitleFadeFastPathTests {
    @Test func steadyStateApplyCachesMaskLocationsAndTracksFollowingState() throws {
        let textLayer = CALayer()
        let fade = TitleFade(textLayer: textLayer, gate: Motion.tabs)
        let frame = CGRect(x: 0, y: 0, width: 80, height: 18)

        let truncated = TitleFadeGeometry(
            textWidth: 160,
            span: 80,
            visibleWidth: 80,
            leadingPadding: 4,
            trailingPadding: 0,
            fadeWidth: 16
        )
        #expect(truncated.isTruncated)
        fade.apply(truncated, frame: frame, animated: false)
        #expect(textLayer.mask != nil)
        #expect(fade.appliedMaskLocations == truncated.maskLocations)
        #expect(!fade.isFollowing)

        // Repeated steady-state apply keeps mask and appliedMaskLocations unchanged.
        let maskLayer = try #require(textLayer.mask as? CAGradientLayer)
        let firstLocations = maskLayer.locations
        fade.apply(truncated, frame: frame, animated: false)
        #expect(textLayer.mask === maskLayer)
        #expect(maskLayer.locations == firstLocations)
        #expect(fade.appliedMaskLocations == truncated.maskLocations)

        // Non-truncated apply clears mask and appliedMaskLocations cleanly.
        let fits = TitleFadeGeometry(
            textWidth: 80,
            span: 200,
            visibleWidth: 200,
            leadingPadding: 4,
            trailingPadding: 0,
            fadeWidth: 16
        )
        #expect(!fits.isTruncated)
        fade.apply(fits, frame: CGRect(x: 0, y: 0, width: 200, height: 18), animated: false)
        #expect(textLayer.mask == nil)
        #expect(fade.appliedMaskLocations == nil)
    }
}
