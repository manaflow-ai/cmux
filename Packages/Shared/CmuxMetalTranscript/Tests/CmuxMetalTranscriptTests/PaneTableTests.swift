#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import Testing

/// A reply's table as wide as React's page draws it (`conversation.css` `.cv-table`): the last column's cells have no
/// right padding, and only its header keeps the corner buttons' room (5f1bf72 kept that room on every row, so a table
/// whose last column is wider than its heading drew 56 px too wide and off center).
@MainActor @Suite("Pane table")
struct PaneTableTests {
    /// The table's rules (left, right) and its lines, laid out in a pane `width` wide.
    static func table(_ rows: String, width: CGFloat) throws -> (left: CGFloat, right: CGFloat, block: LaidBlock) {
        let view = try CodeCardDrawTests.view(width: width, text: rows)
        let document = view.surface.document
        let index = try #require((0..<document.blockCount).first { document.blocks[$0].kind == .table })
        let block = document.laidBlock(index).block
        let rules = block.rects.filter { $0.rect.height == 1 }
        return (try #require(rules.map(\.rect.minX).min()), try #require(rules.map(\.rect.maxX).max()), block)
    }

    static func right(_ line: LaidLine) -> CGFloat {
        line.origin.x + CGFloat(CTLineGetTypographicBounds(line.line, nil, nil, nil) - CTLineGetTrailingWhitespaceWidth(line.line))
    }

    @Test func aTableEndsAtItsLastColumnsText() throws {
        let laid = try Self.table("| Bed | Litres per day | Notes |\n|---|---|---|\n| South | 12 | more in July |\n"
            + "| North | 8 | beans like damp roots |\n", width: 800)
        let text = try #require(laid.block.lines.map(Self.right).max())
        #expect(laid.right - text >= 0 && laid.right - text < 1.5, "the rules run \(laid.right - text) past the text")
        // Centered in the column (16 + 14 in on the left, 16 on the right).
        #expect(abs((laid.left - 30) - (800 - 16 - laid.right)) <= 1)
    }

    /// A last heading wider than its cells keeps the buttons' room after it.
    @Test func aWideLastHeadingKeepsTheButtonsRoom() throws {
        let laid = try Self.table("| Bed | How it is watered |\n|---|---|\n| South | hose |\n", width: 800)
        let heading = try #require(laid.block.lines.map(Self.right).max())
        #expect(laid.right - heading >= 56 && laid.right - heading < 57.5, "\(laid.right - heading)")
    }

    /// Too wide for the column, a table fills it and wraps: every cell's text stays in the table and no word is cut
    /// while the words fit.
    @Test func aWideTableFillsTheColumnAndWrapsBetweenWords() throws {
        let long = "keep the soil damp until the first leaves open and then water every second morning"
        let laid = try Self.table("| Bed | Notes |\n|---|---|\n| South | \(long) |\n| North | \(long) |\n", width: 330)
        #expect(abs(laid.left - 30) < 0.5 && abs(laid.right - (330 - 16)) < 0.5, "\(laid.left) to \(laid.right)")
        #expect(laid.block.lines.map(Self.right).allSatisfy { $0 <= laid.right + 0.5 })
        let words = Set((long + " Bed Notes South North").split(separator: " ").map(String.init))
        let text = laid.block.text as NSString
        for line in laid.block.lines {
            for word in text.substring(with: line.range).split(whereSeparator: \.isWhitespace) {
                #expect(words.contains(String(word)), "a line cuts a word: \(word)")
            }
        }
    }
}
#endif
