import CoreGraphics
@testable import CmuxNextBridge
import Testing

@Suite struct HarnessIconArtworkTests {
    @Test func monogramRendersSquareCGImageWithSharedColorSpace() throws {
        let image = try #require(HarnessIconArtwork.monogram("CL", hue: 210))
        #expect(image.width == HarnessIconArtwork.pixels)
        #expect(image.height == HarnessIconArtwork.pixels)
    }
}
