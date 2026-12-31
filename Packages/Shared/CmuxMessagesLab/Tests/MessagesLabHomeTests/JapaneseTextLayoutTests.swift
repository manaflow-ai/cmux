import AppKit
import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import MessagesLabHome

/// Plain and long Japanese messages containing punctuation (`。`, `、`, `「`,
/// `」`, `（`, `）`) must be measured with the same Core Text kern attribute
/// (`Fixture.bodyKern`) that `PartRenderer.drawText` and `TiledBubble.draw`
/// apply, so drawn glyphs stay inside the text balloon and column.
@MainActor
@Suite struct JapaneseTextLayoutTests {
    private static let wrappedSentence =
        "日本語の文末句点（「。」や「、」など）が吹き出しの右枠からはみ出して描画される。これは折り返し行の確認用テスト文章です。"
    private static let singleLinePunctuation =
        "あ（い）「う」、え。「お」（か）、き。「く」（け）、こ。"

    private static func visibleDrawnWidth(_ attr: NSAttributedString, range: NSRange) -> CGFloat {
        let line = CTLineCreateWithAttributedString(attr.attributedSubstring(from: range))
        let total = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let trailing = CGFloat(CTLineGetTrailingWhitespaceWidth(line))
        return total - trailing
    }

    private static func rightmostDrawnX(drawing: (CGContext) -> Void, width: Int, height: Int) throws -> Int {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        let ctx = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                         bytesPerRow: width * 4, space: colorSpace, bitmapInfo: bitmapInfo))
        ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)
        drawing(ctx)
        let raw = try #require(ctx.data).assumingMemoryBound(to: UInt8.self)
        var maxX = -1
        for y in 0..<height {
            let rowOffset = y * width * 4
            for x in 0..<width where raw[rowOffset + x * 4 + 3] > 0 {
                if x > maxX { maxX = x }
            }
        }
        return maxX
    }

    @Test(arguments: [434.0, 628.0])
    func plainJapanesePunctuationFitsInsideBalloon(windowWidth: Double) throws {
        let width = CGFloat(windowWidth)
        let column = Metrics(width: width).maxTextWidth
        for text in [Self.wrappedSentence, Self.singleLinePunctuation] {
            let (size, maybeLayout) = Sizing.size(of: .text(text, runs: []), width: width, scale: 2)
            let layout = try #require(maybeLayout)
            let innerWidth = size.width - 2 * Fixture.bubblePadX
            let attr = layout.attributed(color: .white, linkColor: .white)
            var checkedLines = 0
            for line in layout.lines where line.range.length > 0 {
                checkedLines += 1
                let drawn = Self.visibleDrawnWidth(attr, range: line.range)
                #expect(drawn <= innerWidth + 0.5, "drawn width \(drawn) exceeds balloon inner width \(innerWidth)")
                #expect(drawn <= column + 0.5, "drawn width \(drawn) exceeds column width \(column)")
            }
            #expect(checkedLines >= 1)

            let body = CGRect(origin: .zero, size: size)
            let canvasWidth = Int(ceil(column + 2 * Fixture.bubblePadX + 120))
            let canvasHeight = Int(ceil(size.height + 16))
            let maxPx = try Self.rightmostDrawnX(drawing: { ctx in
                PartRenderer.drawText(ctx, layout, in: body, outgoing: false)
            }, width: canvasWidth, height: canvasHeight)
            #expect(maxPx >= 0)
            #expect(CGFloat(maxPx) <= body.maxX, "rendered text pixel \(maxPx) overflows balloon right edge \(body.maxX)")
        }
    }

    @Test func longTextBlockJapanesePunctuationFitsInsideColumn() {
        let column = Metrics(width: 628).maxTextWidth
        let text = Self.wrappedSentence + "\n" + Self.singleLinePunctuation
        let block = BlockLayout(string: text as NSString, column: column, final: true)
        let attr = block.attributed(outgoing: false)
        var checkedLines = 0
        for line in block.lines where line.length > 0 {
            checkedLines += 1
            let drawn = Self.visibleDrawnWidth(attr, range: line)
            #expect(drawn <= column + 0.5, "long-text line drawn width \(drawn) exceeds column \(column)")
        }
        #expect(checkedLines >= 3)
    }

    @Test func longTextSelectionGeometryMatchesDrawnGlyphs() throws {
        let text = Self.singleLinePunctuation + "\n" + Self.wrappedSentence
        let idx = LongTextIndex.build(text, lineage: 99_001, markdown: false)
        let layout = LongTextLayout(index: idx, width: 628, markdown: false)
        let bl = layout.blockLayout(0)
        let firstLine = try #require(bl.lines.first)
        #expect(firstLine.length == (Self.singleLinePunctuation as NSString).length)

        // Compare selection highlight width and hit-testing against the drawn CTLine.
        let drawnLine = CTLineCreateWithAttributedString(bl.attributed(outgoing: false).attributedSubstring(from: firstLine))
        let drawnWidth = CGFloat(CTLineGetTypographicBounds(drawnLine, nil, nil, nil))
        let rects = layout.rects(for: firstLine, visible: 0...Fixture.lineHeight)
        let firstRect = try #require(rects.first)
        #expect(abs(firstRect.maxX - drawnWidth) < 0.5,
                "selection rect maxX \(firstRect.maxX) drifted from drawn width \(drawnWidth)")

        // Clicking near the last character's drawn midpoint should resolve to that character, not past end.
        let lastIndex = firstLine.length - 1
        let lastStart = CTLineGetOffsetForStringIndex(drawnLine, lastIndex, nil)
        let hit = layout.offset(at: CGPoint(x: lastStart + 1, y: Fixture.lineHeight / 2))
        #expect(hit == lastIndex, "hit offset \(hit) drifted from drawn character index \(lastIndex)")
    }

    @Test func threadPreviewTruncateFitsJapanesePunctuation() {
        let maxWidth: CGFloat = 180
        let truncated = ThreadPreview.truncate(Self.singleLinePunctuation + Self.wrappedSentence, maxWidth: maxWidth)
        #expect(truncated.hasSuffix("…"))
        let drawnWidth = TextDraw.width(truncated, font: ThreadPreview.textFont)
        #expect(drawnWidth <= maxWidth + 0.5,
                "truncated thread preview width \(drawnWidth) exceeds maxWidth \(maxWidth)")
    }
}
