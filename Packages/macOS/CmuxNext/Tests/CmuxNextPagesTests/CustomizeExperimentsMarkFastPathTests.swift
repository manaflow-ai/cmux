import AppKit
@testable import CmuxNextPages
import Testing

@MainActor @Suite struct CustomizeExperimentsMarkFastPathTests {
    @Test func markViewCachesLayoutKeyAndButtonCachesFittingWidth() throws {
        let mark = CustomizeExperimentsMarkView(frame: NSRect(x: 0, y: 0, width: 240, height: 28))
        mark.show(line: "Experiment on · #91100", help: "Customize PR active", turnOff: "Turn Off")
        mark.layout()
        let firstKey = try #require(mark.cachedLayoutKey)
        let firstWidth = mark.button.fittingWidth
        let widthCache = try #require(mark.button.cachedFittingWidth)
        #expect(widthCache.width == firstWidth)
        #expect(mark.button.fittingWidth == firstWidth)

        // Repeat layout with identical bounds and inputs reuses cachedLayoutKey.
        mark.layout()
        #expect(mark.cachedLayoutKey == firstKey)

        // Repeat configure with identical title keeps cached fitting width intact.
        mark.button.configure(title: "Turn Off")
        #expect(mark.button.cachedFittingWidth?.key == widthCache.key)

        // Changing title invalidates cached fitting width.
        mark.button.configure(title: "Disable All")
        #expect(mark.button.cachedFittingWidth == nil)
        let secondWidth = mark.button.fittingWidth
        #expect(secondWidth > 0)
    }
}
