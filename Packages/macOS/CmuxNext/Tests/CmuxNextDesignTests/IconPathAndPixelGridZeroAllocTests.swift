import CmuxNextIcons
import CoreGraphics
import Testing

/// Verifies the single-pass UTF-8 ``CGPath/icon(_:)`` parser and ``IconPixelGrid/fit(_:toDevice:)``
/// across bundled pack glyphs and edge-case path grammar inputs.
@Suite struct IconPathAndPixelGridZeroAllocTests {
    @Test func parsesTightlyPackedSignedAndScientificPathData() throws {
        let path = try #require(CGPath.icon("M10-5L20.5,3e-1C1,2,3,4,5,6Z"))
        let box = path.boundingBoxOfPath
        #expect(box.minX <= 1.001 && box.maxX >= 20.499)
        #expect(box.minY <= -4.999 && box.maxY >= 5.999)

        let implicitLines = try #require(CGPath.icon("M 2 3 8 9 14 3"))
        #expect(implicitLines.boundingBoxOfPath == CGRect(x: 2, y: 3, width: 12, height: 6))
    }

    @Test func rejectsMalformedOrUnsupportedPathData() {
        #expect(CGPath.icon("") == nil)
        #expect(CGPath.icon("Z") == nil)
        #expect(CGPath.icon("M 1") == nil)
        #expect(CGPath.icon("M 1 2 3") == nil)
        #expect(CGPath.icon("M 1 2 Z 3 4") == nil)
        #expect(CGPath.icon("M 1 2 Q 3 4 5 6") == nil)
        #expect(CGPath.icon("m 1 2 l 3 4") == nil)
        #expect(CGPath.icon("M --1 2") == nil)
        #expect(CGPath.icon("M 1 - 2") == nil)
    }

    @Test func parsesAndPixelFitsBundledIconLayers() throws {
        let drawing = try #require(IconPack.bundled.drawing(for: .search))
        let layers = drawing.layers(style: .line, accent: .none)
        #expect(!layers.isEmpty)
        for layer in layers {
            let parsed = try #require(CGPath.icon(layer.d))
            #expect(!parsed.isEmpty)
        }
        let fitted2x = IconPixelGrid.fit(layers, toDevice: CGAffineTransform(scaleX: 2, y: 2))
        #expect(fitted2x.count == layers.count)
        let fitted1x = IconPixelGrid.fit(layers, toDevice: CGAffineTransform(scaleX: 1, y: 1))
        #expect(fitted1x.count == layers.count)
    }
}
