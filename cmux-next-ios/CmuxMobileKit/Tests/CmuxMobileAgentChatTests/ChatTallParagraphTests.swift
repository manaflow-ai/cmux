#if os(iOS)
import CmuxMobileDesign
import CmuxMobileMarkdown
import Foundation
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// An answer that was one paragraph of about 4,000 words showed as a screen of blank chat where
/// its last lines should be (fleet pair, 2026-12-11). The row was as tall as `measure` said, which
/// counts the font's leading under every line; UILabel draws none and centers its text, so the
/// row's extra height, about 1.7 pt a line, was blank above and below the text: some 500 pt at
/// each end of 4,000 words. A paragraph's or a quote's frame is now at most
/// `ChatNativeLayout.slackLimit` taller than its drawn text, and one under that is as it was.
@MainActor
@Suite struct ChatTallParagraphTests {
    static let environment = ChatNativeEnvironment(width: 362, category: .large, wrapCode: false)

    static func words(_ count: Int) -> String {
        let filler = ["the", "dialer", "retries", "after", "each", "relay", "answer", "with", "backoff", "capped", "at", "thirty", "seconds"]
        return (0..<count).map { $0 % 10 == 0 ? "w\($0)x" : filler[$0 % filler.count] }.joined(separator: " ")
    }

    static func row(_ kind: MarkdownBlock.Kind) throws -> (layout: ChatNativeLayout, run: ChatNativeLayout.Text) {
        let layout = try #require(ChatNativeLayout.make(.block(messageID: "m", block: MarkdownBlock(id: 0, kind: kind)), id: "m#0",
                                                        expanded: false, environment: environment), "the block is drawn natively")
        guard case .drawn(let drawn) = layout.content, let run = drawn.texts.first, drawn.texts.count == 1 else {
            throw CancellationError()
        }
        return (layout, run)
    }

    /// The blank a label leaves above its text and below it: half of what its frame is taller than
    /// the text it draws.
    static func blank(_ run: ChatNativeLayout.Text) -> CGFloat {
        (run.frame.height - ChatNativeLayout.measureDrawn(run.text, width: run.frame.width).height) / 2
    }

    /// 2,000, 4,000 and 6,000 words in one paragraph: the text ends within 17 pt of the row's end
    /// (before: 250, 500 and 750 pt of blank at each end).
    @Test(arguments: [2_000, 4_000, 6_000])
    func aVeryLongParagraphEndsWhereItsRowEnds(words: Int) throws {
        let (layout, run) = try Self.row(.paragraph(Self.words(words)))
        let blank = Self.blank(run)
        let before = (ChatNativeLayout.measure(run.text, width: run.frame.width).height - ChatNativeLayout.measureDrawn(run.text, width: run.frame.width).height) / 2
        print("CMUX_TALL_PARAGRAPH \(words) words: row \(layout.height) pt, blank at each end \(blank) pt (as measured with leading: \(before) pt)")
        #expect(blank >= 0, "the frame holds all of the text")
        #expect(blank <= ChatNativeLayout.slackLimit / 2 + 0.34, "\(words) words: \(blank) pt of blank chat above and below the text")
        #expect(run.frame.height == layout.height && run.frame.minY == 0, "the row is its text's frame")
        #expect(before > 100, "the leading alone made \(before) pt of blank at each end: this test would not catch the bug")
    }

    /// A paragraph whose frame is within the limit of its text is laid out exactly as before.
    @Test(arguments: [1, 12, 40, 80, 110])
    func anOrdinaryParagraphIsAsItWas(words: Int) throws {
        let (layout, run) = try Self.row(.paragraph(Self.words(words)))
        let was = ChatNativeLayout.measure(run.text, width: Self.environment.width)
        let slack = was.height - ChatNativeLayout.measureDrawn(run.text, width: Self.environment.width).height
        print("CMUX_TALL_PARAGRAPH \(words) words: \(was.height) pt with leading, \(slack) pt more than drawn")
        try #require(slack <= ChatNativeLayout.slackLimit, "\(words) words is past the limit (\(slack) pt): not this test's case")
        #expect(layout.height == was.height, "\(words) words: \(layout.height) pt, was \(was.height) pt")
        #expect(run.frame == CGRect(x: 0, y: 0, width: Self.environment.width, height: was.height))
    }

    /// While a paragraph streams past the limit its row grows by a line at a time: never shorter
    /// than it was, never a jump.
    @Test func aParagraphGrowingPastTheLimitNeverJumps() throws {
        var last: CGFloat = 0
        var crossed = false, wasUnder = false
        for count in stride(from: 100, through: 500, by: 3) {
            let (layout, run) = try Self.row(.paragraph(Self.words(count)))
            let whole = ChatNativeLayout.measure(run.text, width: run.frame.width).height
            if layout.height < whole { crossed = true } else { wasUnder = true }
            #expect(layout.height >= last, "\(count) words: the row shrank from \(last) to \(layout.height) pt")
            #expect(layout.height - last <= 30 || last == 0, "\(count) words: the row jumped from \(last) to \(layout.height) pt")
            last = layout.height
        }
        #expect(wasUnder && crossed, "the range covers both sides of the limit")
    }

    /// A long quote is held to the same limit, its bar as tall as its frame.
    @Test func aVeryLongQuoteEndsWhereItsRowEnds() throws {
        let kind = MarkdownBlock.Kind.quote(Self.words(4_000))
        let (layout, run) = try Self.row(kind)
        #expect(Self.blank(run) <= ChatNativeLayout.slackLimit / 2 + 0.34)
        guard case .drawn(let drawn) = layout.content else { return }
        #expect(drawn.bars.first?.height == layout.height)
    }
}
#endif
