import Foundation
import Testing
@testable import CmuxMobileTerminal

/// T124: a long press on a link selects the whole link, its other rows included; a press that
/// lands on the blank end of the row above a link (a finger's touch reads a little high) takes
/// that link; a finger that trembles after the press keeps the selection.
@Suite struct TerminalLinkPressTests {
    static let columns = TerminalSelectionOpenLinkTests.columns
    static let reply = TerminalSelectionOpenLinkTests.reply

    private func finder(_ rows: [String] = reply, columns: Int = columns) -> TerminalLinkFinder {
        TerminalLinkFinder(rows: rows, firstRow: 0, columns: columns)
    }

    private func cell(_ row: Int, _ column: Int) -> TerminalCellPoint { TerminalCellPoint(row: row, column: column) }

    /// A long press on a URL selects all of it, its other rows included, not the row's word.
    @Test func aLongPressSelectsTheWholeWrappedLink() {
        let rows = ["  - PR: https://github.com/manaflow-ai/cm", "ux/pull/86709 (draft)"]
        let finder = finder(rows, columns: 41)
        let pressed = TerminalTextSelection.pressed(at: cell(1, 3), line: { rows.indices.contains($0) ? rows[$0] : nil },
                                                    columns: 41, link: { finder.link(row: $0.row, column: $0.column) })
        #expect(pressed == TerminalTextSelection(anchor: cell(0, 8), head: cell(1, 12)))
    }

    /// The video's first press: the finger was on the path, the touch landed on the blank end
    /// of the row above it. The press takes the link on the row under it, not a blank cell.
    @Test func aPressPastTheEndOfTheRowAboveALinkSelectsTheLink() {
        let finder = finder()
        let rows = Self.reply
        let pressed = TerminalTextSelection.pressed(at: cell(4, 44), line: { rows.indices.contains($0) ? rows[$0] : nil },
                                                    columns: Self.columns, link: { finder.link(row: $0.row, column: $0.column) })
        #expect(pressed == TerminalTextSelection(anchor: cell(5, 2), head: cell(5, 53)))
        // A word that is not a link stays the word; a blank row with no link near stays one cell.
        let word = TerminalTextSelection.pressed(at: cell(3, 43), line: { rows.indices.contains($0) ? rows[$0] : nil },
                                                 columns: Self.columns, link: { finder.link(row: $0.row, column: $0.column) })
        #expect(word == TerminalTextSelection(anchor: cell(3, 42), head: cell(3, 44)))
        let blank = TerminalTextSelection.pressed(at: cell(2, 10), line: { _ in "" }, columns: Self.columns, link: { _ in nil })
        #expect(blank == TerminalTextSelection(anchor: cell(2, 10), head: cell(2, 10)))
    }

    /// Only a blank cell looks at the rows beside it: a press on a punctuation mark above a
    /// link selects the mark.
    @Test func aPressOnPunctuationAboveALinkSelectsThePunctuation() {
        let rows = ["  done !", "  https://cmux.com/docs/ios"]
        let finder = finder(rows, columns: 40)
        let pressed = TerminalTextSelection.pressed(at: cell(0, 7), line: { rows.indices.contains($0) ? rows[$0] : nil },
                                                    columns: 40, link: { finder.link(row: $0.row, column: $0.column) })
        #expect(pressed == TerminalTextSelection(anchor: cell(0, 7), head: cell(0, 7)))
    }

    /// A finger that trembles on the pressed link keeps the whole link; moving past it extends.
    @Test func aPressThatMovesInsideTheSelectionKeepsIt() {
        let link = TerminalTextSelection(anchor: cell(1, 12), head: cell(1, 55))
        #expect(link.extended(to: cell(1, 30)) == link)
        #expect(link.extended(to: cell(2, 3)) == TerminalTextSelection(anchor: cell(1, 12), head: cell(2, 3)))
        #expect(link.extended(to: cell(0, 4)) == TerminalTextSelection(anchor: cell(1, 55), head: cell(0, 4)))
    }
}
