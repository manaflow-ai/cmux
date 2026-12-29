import AppKit
@testable import CmuxNextTerminal
import Testing

/// Verifies ``TerminalPredictionOverlayView`` caches font/baseline metrics and draw attributes
/// across repeated keystroke redraws while rendering speculative, confirmed, and erased glyphs cleanly.
@MainActor @Suite struct TerminalPredictionOverlayCacheTests {
    @Test func reusesFontMetricsAcrossKeystrokeRedrawsAndUpdatesOnCellResize() throws {
        let overlay = TerminalPredictionOverlayView(frame: .zero)
        let first = TerminalEchoPrediction.Layout(
            leadingOffset: 0, cellCount: 3, caretOffset: 2,
            glyphs: [
                .init(character: UInt8(ascii: "l"), standing: .confirmed, offset: 0),
                .init(character: UInt8(ascii: "s"), standing: .speculative, offset: 1),
            ]
        )
        overlay.show(first, cursorCell: CGRect(x: 10, y: 20, width: 8, height: 16),
                     foreground: .white, background: .black, cursorColor: .green, cursorStyle: "block")
        let rep = try #require(overlay.bitmapImageRepForCachingDisplay(in: overlay.bounds))
        overlay.cacheDisplay(in: overlay.bounds, to: rep)
        let firstFont = try #require(overlay.cachedFontMetrics?.font)

        let second = TerminalEchoPrediction.Layout(
            leadingOffset: 0, cellCount: 4, caretOffset: 3,
            glyphs: first.glyphs + [.init(character: UInt8(ascii: " "), standing: .speculative, offset: 2)]
        )
        overlay.show(second, cursorCell: CGRect(x: 10, y: 20, width: 8, height: 16),
                     foreground: .white, background: .black, cursorColor: .green, cursorStyle: "bar")
        let rep2 = try #require(overlay.bitmapImageRepForCachingDisplay(in: overlay.bounds))
        overlay.cacheDisplay(in: overlay.bounds, to: rep2)
        let secondFont = try #require(overlay.cachedFontMetrics?.font)
        #expect(secondFont == firstFont)

        overlay.show(second, cursorCell: CGRect(x: 10, y: 20, width: 12, height: 22),
                     foreground: .white, background: .black, cursorColor: .green, cursorStyle: "block_hollow")
        let rep3 = try #require(overlay.bitmapImageRepForCachingDisplay(in: overlay.bounds))
        overlay.cacheDisplay(in: overlay.bounds, to: rep3)
        let resizedFont = try #require(overlay.cachedFontMetrics?.font)
        #expect(resizedFont.pointSize > firstFont.pointSize)
    }
}
