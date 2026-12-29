import AppKit
@testable import CmuxNextDesign
import Testing

/// Verifies that ``ChromeLabel/updateLayer()`` skips re-rasterization across unchanged repaints and
/// cached weight swaps, and that ``PopupRowView`` and ``GlassMenuStepperButton`` reuse cached draw paths.
@MainActor @Suite struct ChromeLabelAndDrawPathCacheTests {
    private static func render(_ view: NSView) throws {
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
    }

    @Test func chromeLabelSkipsDuplicateGlyphDrawsAcrossRepaintsAndWeightSwaps() {
        let label = ChromeLabel(labelWithString: "Workspace")
        label.frame = NSRect(origin: .zero, size: label.naturalSize)
        label.wantsLayer = true
        label.textColor = .white
        label.updateLayer()
        #expect(label.glyphDraws == 1)

        // Repeated updateLayer at identical state does not redraw glyphs.
        label.updateLayer()
        #expect(label.glyphDraws == 1)

        // Switching to a second stem weight rasterizes once, then swapping back reuses the cached weight.
        label.textColor = .black
        label.updateLayer()
        let afterTwoWeights = label.glyphDraws
        label.textColor = .white
        label.updateLayer()
        #expect(label.glyphDraws == afterTwoWeights)

        // Mutating text invalidates the version key and draws once more.
        label.stringValue = "Updated"
        label.updateLayer()
        #expect(label.glyphDraws == afterTwoWeights + 1)
    }

    @Test func popupRowReusesHighlightPathsAndInvalidatesOnResize() throws {
        let row = PopupRowView(leading: nil, title: "Open")
        row.frame = NSRect(x: 0, y: 0, width: 200, height: 28)
        row.isHighlighted = true

        try Self.render(row)
        let first = try #require(row.cachedHighlightPaths)

        try Self.render(row)
        let second = try #require(row.cachedHighlightPaths)
        #expect(second.fill === first.fill)
        #expect(second.ring === first.ring)

        row.frame.size.width = 240
        try Self.render(row)
        let resized = try #require(row.cachedHighlightPaths)
        #expect(resized.fill !== first.fill)
    }

    @Test func glassMenuStepperButtonReusesFillPathAcrossRedraws() throws {
        let button = GlassMenuStepperButton(symbol: "minus", label: "Zoom Out")
        button.frame = NSRect(x: 0, y: 0, width: 28, height: 28)

        try Self.render(button)
        let first = try #require(button.cachedFillPath)

        try Self.render(button)
        let second = try #require(button.cachedFillPath)
        #expect(second.path === first.path)

        button.frame = NSRect(x: 0, y: 0, width: 36, height: 28)
        try Self.render(button)
        let resized = try #require(button.cachedFillPath)
        #expect(resized.path !== first.path)
    }
}
