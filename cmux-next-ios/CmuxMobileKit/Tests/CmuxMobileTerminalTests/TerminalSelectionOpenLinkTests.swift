import Foundation
import Testing
@testable import CmuxMobileTerminal

/// T124: a selection over a link or a path an agent printed offers Open Link, and a long press
/// on one selects the whole of it. The rows are a Claude Code reply as an iPhone shows it
/// (60 columns): a pull request's URL, a `~/…` report path, and a path the reply wrapped onto
/// a row of its own.
@Suite struct TerminalSelectionOpenLinkTests {
    static let columns = 60
    static let reply = [
        "  - PR: https://github.com/manaflow-ai/cmux/pull/86709",
        "  - Report: ~/Development/reports/agent-triple-logo.html",
        "",
        "- Report: now covers only the iPhone. The Mac and",
        "  web-view material moved to",
        "  ~/Development/reports/agent-triple-logo-mac-dropped/.",
    ]

    private func finder(_ rows: [String] = reply, columns: Int = columns) -> TerminalLinkFinder {
        TerminalLinkFinder(rows: rows, firstRow: 0, columns: columns)
    }

    /// The link the edit menu offers for a selection from `start` to `end`.
    private func menuLink(_ start: TerminalCellPoint, _ end: TerminalCellPoint,
                          rows: [String] = reply, columns: Int = columns) -> URL? {
        let spans = TerminalTextSelection(anchor: start, head: end).rowSpans(columns: columns)
        return TerminalSelectionLink.resolve(hyperlinks: [], textLinks: finder(rows, columns: columns).links(touching: spans))
    }

    private func cell(_ row: Int, _ column: Int) -> TerminalCellPoint { TerminalCellPoint(row: row, column: column) }

    @Test func aPlainURLOffersOpenLink() {
        let url = menuLink(cell(0, 30), cell(0, 35))
        #expect(url?.absoluteString == "https://github.com/manaflow-ai/cmux/pull/86709")
    }

    @Test func aURLWrappedAcrossRowsIsOneLink() {
        // A narrower phone: the program broke the URL at the right edge.
        let rows = ["  - PR: https://github.com/manaflow-ai/cm", "ux/pull/86709 (draft)"]
        let link = menuLink(cell(1, 2), cell(1, 4), rows: rows, columns: 41)
        #expect(link?.absoluteString == "https://github.com/manaflow-ai/cmux/pull/86709")
    }

    /// The video's "Report:" row: a path under the Mac's home folder, as Claude Code prints it.
    @Test func aHomePathOffersOpenLink() throws {
        let url = try #require(menuLink(cell(1, 12), cell(1, 55)))
        #expect(url.isFileURL)
        // Copy Path copies it as printed, not a path on this iPhone.
        #expect(TerminalSelectionLink.copyText(url) == "~/Development/reports/agent-triple-logo.html")
    }

    @Test func anAbsolutePathOffersOpenLink() {
        let url = menuLink(cell(0, 10), cell(0, 12), rows: ["see /Users/me/reports/proof.html now"])
        #expect(url == URL(fileURLWithPath: "/Users/me/reports/proof.html"))
        #expect(url.map(TerminalSelectionLink.copyText) == "/Users/me/reports/proof.html")
    }

    @Test func trailingPunctuationIsTrimmed() throws {
        let url = try #require(menuLink(cell(5, 30), cell(5, 33)))
        #expect(TerminalSelectionLink.copyText(url) == "~/Development/reports/agent-triple-logo-mac-dropped/")
        let web = menuLink(cell(0, 10), cell(0, 12), rows: ["(see https://cmux.com/blog)."])
        #expect(web?.absoluteString == "https://cmux.com/blog")
    }

    @Test func aTildeThatIsNotAHomePathIsNoLink() {
        for text in ["~", "~/", "~user/x", "a~/b/c", "~/ next"] {
            #expect(menuLink(cell(0, 0), cell(0, 8), rows: [text]) == nil, "\(text)")
        }
    }
}
