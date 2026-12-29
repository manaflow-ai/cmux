import AppKit
@testable import CmuxNextBrowser
import Testing

@MainActor @Suite struct AnnotatePageButtonFastPathTests {
    @Test func annotatePageButtonCachesGlyphLayoutTintAndFill() throws {
        let button = AnnotatePageButton(frame: NSRect(x: 0, y: 0, width: 24, height: 24))
        let glyph1 = try #require(button.cachedGlyph)
        button.layoutSubtreeIfNeeded()
        let layout1 = try #require(button.cachedLayoutKey)
        button.needsLayout = true
        button.layoutSubtreeIfNeeded()
        #expect(button.cachedLayoutKey == layout1)
        #expect(button.cachedGlyph?.image === glyph1.image)

        button.updateLayer()
        let tintOff = try #require(button.appliedTintColor)
        let fillOff = try #require(button.appliedFillColor)
        button.updateLayer()
        #expect(button.appliedTintColor == tintOff)
        #expect(button.appliedFillColor == fillOff)

        button.isOn = true
        button.updateLayer()
        #expect(button.appliedTintColor != tintOff)
        #expect(button.appliedFillColor != fillOff)
    }
}
