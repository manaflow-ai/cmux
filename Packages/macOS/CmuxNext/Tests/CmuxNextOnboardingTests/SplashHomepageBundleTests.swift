@testable import CmuxNextOnboarding
import CoreGraphics
import Testing

@Suite struct SplashHomepageBundleTests {
    @Test func bundledTourHomepageWebPDecodesWithExactDimensions() async throws {
        let image = try #require(await SplashHomepage.loadFallback())
        #expect(image.width == 1260)
        #expect(image.height == 900)
    }
}
