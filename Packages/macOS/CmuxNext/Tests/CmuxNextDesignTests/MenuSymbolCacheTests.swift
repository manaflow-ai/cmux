import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor
@Suite struct MenuSymbolCacheTests {
    @Test func menuSymbolReusesCachedTemplateImageAndRejectsUnknownNames() throws {
        _ = NSApplication.shared
        let first = try #require(NSImage.menuSymbol("pin"))
        #expect(first.isTemplate)
        let second = try #require(NSImage.menuSymbol("pin"))
        #expect(first === second)

        #expect(NSImage.menuSymbol("cmux.not.a.real.symbol.name") == nil)
    }
}
