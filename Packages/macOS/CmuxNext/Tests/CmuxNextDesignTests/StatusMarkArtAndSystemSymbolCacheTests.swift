import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor
@Suite struct StatusMarkArtAndSystemSymbolCacheTests {
    @Test func statusMarkArtReusesCachedCGImageAcrossIdenticalRequests() throws {
        let first = try #require(StatusMarkArt.mask(.glyph(.check), pixels: 24))
        let second = try #require(StatusMarkArt.mask(.glyph(.check), pixels: 24))
        #expect(first === second)

        let larger = try #require(StatusMarkArt.mask(.glyph(.check), pixels: 32))
        #expect(larger !== first)

        let differentMark = try #require(StatusMarkArt.mask(.glyph(.dot), pixels: 24))
        #expect(differentMark !== first)

        #expect(StatusMarkArt.mask(.glyph(.check), pixels: 0) == nil)
    }

    @Test func systemSymbolCachesCatalogAvailabilityForValidAndInvalidNames() {
        #expect(NSImage.isSystemSymbol("pin"))
        #expect(NSImage.isSystemSymbol("pin"))
        #expect(!NSImage.isSystemSymbol("cmux.nonexistent.symbol.cache.test"))
        #expect(!NSImage.isSystemSymbol("cmux.nonexistent.symbol.cache.test"))
        #expect(NSImage.systemSymbol("cmux.nonexistent.symbol.cache.test", fallback: nil) == nil)
        #expect(NSImage.systemSymbol("cmux.nonexistent.symbol.cache.test") != nil)
    }
}
