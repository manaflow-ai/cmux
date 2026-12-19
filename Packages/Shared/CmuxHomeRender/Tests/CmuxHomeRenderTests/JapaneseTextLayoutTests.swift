import CmuxHomeCore
import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import CmuxHomeRender

/// Japanese punctuation (`。`, `、`, `「`, `」`, `（`, `）`) and bold mention
/// runs must be measured with the same Core Text attributes (`bold` and
/// `Style.bodyKern`) that `PartDrawing.drawText` uses when rendering, so drawn
/// glyphs never overflow the bubble's right edge.
@MainActor
@Suite struct JapaneseTextLayoutTests {
    private static let wrappedSentence =
        "日本語の文末句点（「。」や「、」など）が吹き出しの右枠からはみ出して描画される。これは折り返し行の確認用テスト文章です。"
    private static let singleLinePunctuation =
        "あ（い）「う」、え。「お」（か）、き。「く」（け）、こ。"
    private static let mentionSentence =
        "@cmux-chief 日本語のメンション付きメッセージ（「。」や「、」）の確認です。"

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

    @Test(arguments: [240.0, 358.4, 480.0])
    func wrappedJapanesePunctuationFitsInsideBubble(wrapWidth: Double) {
        let cache = MeasureCache()
        let wrap = CGFloat(wrapWidth)
        let entry = cache.measure(item: IdempotencyKey("jp_wrap"), part: 0, text: Self.wrappedSentence, bold: [], wrapWidth: wrap)
        #expect(entry.layout.lines.count > 1)
        let innerWidth = entry.size.width - 2 * Style.bubblePadX
        let attr = entry.layout.attributed(font: Style.bodyFont, color: Fixtures.palette.incomingText.cgColor)
        var checkedLines = 0
        for line in entry.layout.lines where line.range.length > 0 {
            checkedLines += 1
            let drawn = Self.visibleDrawnWidth(attr, range: line.range)
            #expect(drawn <= innerWidth + 0.5, "line drawn width \(drawn) exceeds bubble inner width \(innerWidth)")
            #expect(drawn <= wrap + 0.5, "line drawn width \(drawn) exceeds wrap width \(wrap)")
        }
        #expect(checkedLines > 1)
    }

    @Test func singleLineJapanesePunctuationStaysInsideRenderedBubble() throws {
        let cache = MeasureCache()
        let wrap = Metrics(width: 628).maxTextWidth
        let entry = cache.measure(item: IdempotencyKey("jp_single"), part: 0, text: Self.singleLinePunctuation, bold: [], wrapWidth: wrap)
        #expect(entry.layout.lines.count == 1)

        let innerWidth = entry.size.width - 2 * Style.bubblePadX
        let attr = entry.layout.attributed(font: Style.bodyFont, color: Fixtures.palette.incomingText.cgColor)
        let drawn = Self.visibleDrawnWidth(attr, range: entry.layout.lines[0].range)
        #expect(drawn <= innerWidth + 0.5, "single-line drawn width \(drawn) exceeds bubble inner width \(innerWidth)")

        let body = CGRect(origin: .zero, size: entry.size)
        let canvasWidth = Int(ceil(wrap + 2 * Style.bubblePadX + 120))
        let canvasHeight = Int(ceil(entry.size.height + 16))
        let maxPx = try Self.rightmostDrawnX(drawing: { ctx in
            PartDrawing.drawText(ctx, entry.layout, in: body, outgoing: false, palette: Fixtures.palette)
        }, width: canvasWidth, height: canvasHeight)
        #expect(maxPx >= 0)
        #expect(CGFloat(maxPx) <= body.maxX, "rendered text pixel \(maxPx) overflows bubble right edge \(body.maxX)")
    }

    @Test func boldMentionWithJapanesePunctuationFitsInsideBubble() {
        let cache = MeasureCache()
        let wrap = Metrics(width: 628).maxTextWidth
        let boldRange = NSRange(location: 0, length: ("@cmux-chief" as NSString).length)
        let entry = cache.measure(item: IdempotencyKey("jp_mention"), part: 0, text: Self.mentionSentence, bold: [boldRange], wrapWidth: wrap)
        let innerWidth = entry.size.width - 2 * Style.bubblePadX
        let attr = entry.layout.attributed(font: Style.bodyFont, color: Fixtures.palette.incomingText.cgColor)
        var checkedLines = 0
        for line in entry.layout.lines where line.range.length > 0 {
            checkedLines += 1
            let drawn = Self.visibleDrawnWidth(attr, range: line.range)
            #expect(drawn <= innerWidth + 0.5, "bold mention line width \(drawn) exceeds bubble inner width \(innerWidth)")
        }
        #expect(checkedLines >= 1)
    }
}
