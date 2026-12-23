#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import CoreText
import Testing

/// What an opened message was made from, under its card (IncomingMessageCard.tsx `.cv-received__details`): React stops it at 240 and
/// scrolls it, and Metal drew every line of it, so a long one pushed the chat down by its whole height.
@MainActor @Suite("An opened message's Details")
struct MessageDetailsTests {
    private typealias Boxes = ScrollBoxTests

    private static func details(_ lines: Int, word: String = "Details", open: Bool = true) -> TranscriptItem {
        let title = MacAgentPaneMarks.card + "received-details" + MacAgentPaneMarks.field + word + (open ? MacAgentPaneMarks.open : "")
        return TranscriptItem(id: "call", role: .assistant, kind: .tool, title: title,
                              string: open ? (1...lines).map { "note \($0)" }.joined(separator: "\n") : "")
    }

    /// The line and its room are 38, the card's paddings 16, and 7 stand under it. Twelve lines fit 240, thirteen do not.
    @Test func aLongOneIsStoppedAt240() throws {
        let around = 38.0 + 7, card: [(lines: Int, height: Double)] = [(3, 70), (12, 232), (13, 240), (40, 240)]
        for (lines, height) in card {
            let drawn = Boxes.callHeight(try Boxes.view(Self.details(lines)))
            #expect(drawn == around + height, "\(lines) lines")
        }
        #expect(Boxes.shown(try Boxes.view(Self.details(12))).band == nil)
    }

    /// It scrolls under the pointer to its last line, the card's foot drawn round over what goes on below it. At its end a wheel
    /// goes on to the chat, as over any output.
    @Test func itScrollsToItsEnd() throws {
        let view = try Boxes.view(Self.details(40)), viewport = view.surface.viewport
        let first = Boxes.shown(view), middle = try Boxes.middle(view)
        #expect(first.lines.first == "note 1" && !first.lines.contains("note 40") && first.band?.card != nil)
        // So does one on its padding, over its first line.
        let top = try #require(first.band).top
        #expect(viewport.scrollBox(at: CGPoint(x: 400, y: top - 4), by: 10) == "call")
        #expect(viewport.scrollBox(at: middle, by: 10) == "call")
        #expect(viewport.scrollBox("call", by: 10_000))
        let end = Boxes.shown(view)
        #expect(end.lines.last == "note 40" && !end.lines.contains("note 1") && end.band?.card == nil)
        #expect(viewport.scrollBox(at: middle, by: 10) == nil && viewport.scrollBox(at: middle, by: -10) == "call")
    }

    /// Its scrollbar takes 8 of a card that scrolls: its lines wrap that much earlier.
    @Test func itsLinesKeepClearOfTheScrollbar() throws {
        let words = String(repeating: "beds and paths ", count: 30)
        func reach(_ lines: Int) throws -> Double {
            var item = Self.details(1)
            item.text = Array(([words] + (1..<lines).map { "note \($0)" }).joined(separator: "\n").utf8)
            let document = try Boxes.view(item).surface.document, block = document.firstBlock(ofItem: 1) + 1
            let laid = document.laidBlock(block).block
            return laid.lines.map { Double(CTLineGetTypographicBounds($0.line, nil, nil, nil) - CTLineGetTrailingWhitespaceWidth($0.line)) }.max() ?? 0
        }
        let column = MacAgentPanePresenter().reach(width: 800), room = Double(column.upperBound - column.lowerBound) - 16 - 24
        let short = try reach(2), long = try reach(30)
        #expect(short <= room && long <= room - 8 && short > room - 60, "\(short) and \(long) of \(room)")
    }

    /// Under a message this chat sent the same line is Raw. Closed, it is the line alone.
    @Test func itSaysWhatThePageCallsIt() throws {
        let view = try Boxes.view(Self.details(1, word: "Raw", open: false)), document = view.surface.document
        let laid = document.laidBlock(document.firstBlock(ofItem: 1)).block
        #expect(laid.controls.map(\.label) == ["Raw"] && laid.controls.map(\.action) == ["toggle"])
        #expect(Boxes.callHeight(view) == 42)
    }

    /// The call under Raw stands at the card's text column with all it draws.
    @Test(arguments: ScrollBoxTests.Call.allCases) func aRowSetInKeepsItsRightEdge(call: ScrollBoxTests.Call) throws {
        func edges(_ indent: Double) throws -> (left: CGFloat, right: CGFloat, lines: CGFloat) {
            var item = call.item(lines: 3)
            item.indent = indent
            let document = try Boxes.view(item).surface.document, first = document.firstBlock(ofItem: 1)
            let blocks = (first..<document.firstBlock(ofItem: 2)).map { document.laidBlock($0).block }
            let rects = blocks.flatMap(\.rects).map(\.rect), last = try #require(blocks.last?.lines.first)
            return (try #require(rects.map(\.minX).min()), try #require(rects.map(\.maxX).max()), last.origin.x)
        }
        let flush = try edges(0), inside = try edges(16)
        #expect(inside.left == flush.left + 16 && inside.right == flush.right && inside.lines == flush.lines + 16)
    }
}
#endif
