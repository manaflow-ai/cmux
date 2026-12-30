import AppKit
@testable import CmuxNextAgentPane
import Testing

@MainActor @Suite struct HarnessSymbolImagesEvictionTests {
    @Test func boundedFIFOEvictionRetainsRecentSymbolsInsteadOfWipingAllEntries() throws {
        _ = NSApplication.shared
        let images = HarnessSymbolImages(limit: 2)

        _ = try #require(images.dataURL("terminal"))
        _ = try #require(images.dataURL("globe"))
        #expect(images.cachedCount == 2)
        #expect(images.drawCount == 2)

        // Cached entry hits without redrawing PNG.
        _ = try #require(images.dataURL("globe"))
        #expect(images.drawCount == 2)

        // Inserting a 3rd symbol evicts only the oldest ("terminal"), keeping "globe" cached.
        _ = try #require(images.dataURL("star"))
        #expect(images.cachedCount == 2)
        #expect(images.drawCount == 3)

        _ = try #require(images.dataURL("globe"))
        #expect(images.drawCount == 3)

        _ = try #require(images.dataURL("terminal"))
        #expect(images.drawCount == 4)
    }
}
