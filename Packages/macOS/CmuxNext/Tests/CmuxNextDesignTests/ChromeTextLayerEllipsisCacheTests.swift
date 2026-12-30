import AppKit
@testable import CmuxNextDesign
import CoreText
import Testing

/// ``ChromeTextLayer`` caches the truncation ellipsis `CTLine` per `font` across repeated
/// truncated redraws (width changes, text updates, and stem-weight swaps) and invalidates on font change.
@MainActor @Suite struct ChromeTextLayerEllipsisCacheTests {
    private static func display(_ layer: ChromeTextLayer) {
        layer.layoutIfNeeded()
        layer.sublayers?.first?.mask?.displayIfNeeded()
    }

    @Test func cachesEllipsisLinePerFontAcrossTruncatedRedraws() {
        let layer = ChromeTextLayer()
        layer.contentsScale = 2
        layer.truncation = .end
        layer.font = NSFont.systemFont(ofSize: 12)
        layer.bounds = CGRect(x: 0, y: 0, width: 32, height: 18)

        var builtPointSizes: [Int] = []
        layer.makeEllipsisLine = { font in
            builtPointSizes.append(Int(font.pointSize))
            return CTLineCreateWithAttributedString(NSAttributedString(string: "\u{2026}", attributes: [
                .font: font, NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
            ]))
        }

        layer.string = "A very long tab title that must truncate"
        Self.display(layer)
        // Narrower width and new string both redraw truncated text with the same font -> reuse ellipsis CTLine.
        layer.bounds = CGRect(x: 0, y: 0, width: 24, height: 18)
        Self.display(layer)
        layer.string = "Another long title that also truncates cleanly"
        Self.display(layer)
        #expect(builtPointSizes == [12])

        // Font change invalidates and rebuilds the ellipsis CTLine once.
        layer.font = NSFont.systemFont(ofSize: 15)
        Self.display(layer)
        layer.bounds = CGRect(x: 0, y: 0, width: 20, height: 20)
        Self.display(layer)
        #expect(builtPointSizes == [12, 15])
    }
}
