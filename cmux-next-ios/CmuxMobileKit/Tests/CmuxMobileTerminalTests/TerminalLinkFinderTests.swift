import Foundation
import Testing
@testable import CmuxMobileTerminal

/// A tap on a web link in the terminal finds the whole URL, as the Mac's Cmd-click does
/// (`TerminalWrappedLink`): on its row, or across the rows a program broke it onto.
@Suite struct TerminalLinkFinderTests {
    @Test func aLinkOnOneRowIsFoundWhereverItIsTapped() {
        let finder = TerminalLinkFinder(rows: ["docs at https://cmux.com/docs/next, see"], firstRow: 40, columns: 80)
        for column in [8, 20, 33] {
            #expect(finder.link(row: 40, column: column)?.url.absoluteString == "https://cmux.com/docs/next")
        }
        // The comma after it, the words around it: no link.
        #expect(finder.link(row: 40, column: 34) == nil)
        #expect(finder.link(row: 40, column: 2) == nil)
    }

    @Test func aLinkTheProgramBrokeAtTheEdgeIsJoined() {
        // 20 columns: Claude Code broke the URL at the right edge.
        let rows = ["  ⎿ https://example",
                    ".com/a/b?x=1 done"]
        let finder = TerminalLinkFinder(rows: rows, firstRow: 0, columns: 19)
        let link = finder.link(row: 1, column: 3)
        #expect(link?.url.absoluteString == "https://example.com/a/b?x=1")
        #expect(link?.segments == [TerminalLink.Segment(row: 0, start: 4, end: 18), TerminalLink.Segment(row: 1, start: 0, end: 11)])
        #expect(finder.link(row: 0, column: 6)?.url.absoluteString == "https://example.com/a/b?x=1")
    }

    @Test func proseOnTheNextRowIsNotPartOfALinkThatEndsShortOfTheEdge() {
        let rows = ["open https://cmux.com now",
                    "and then more text"]
        let finder = TerminalLinkFinder(rows: rows, firstRow: 0, columns: 80)
        #expect(finder.link(row: 0, column: 10)?.url.absoluteString == "https://cmux.com")
        #expect(finder.link(row: 1, column: 1) == nil)
    }

    @Test func onlyWebLinksAndWideCharactersKeepTheirCells() {
        // A file URL or a bare host is not a web link; a wide character before a link
        // shifts its cells by two.
        #expect(TerminalLinkFinder(rows: ["file:///etc/passwd"], firstRow: 0, columns: 80).link(row: 0, column: 5) == nil)
        let finder = TerminalLinkFinder(rows: ["日本 http://a.io/x"], firstRow: 0, columns: 80)
        let link = finder.link(row: 0, column: 6)
        #expect(link?.url.absoluteString == "http://a.io/x")
        #expect(link?.segments == [TerminalLink.Segment(row: 0, start: 5, end: 17)])
        #expect(finder.link(row: 0, column: 1) == nil)
    }

    /// Codex's plain (non-TUI) reply on a 58-column phone: its word wrapper broke each URL
    /// after a `/` or `-` where the next piece did not fit, short of the right edge, and
    /// hung the rest under the bullet's text.
    static let codexReply = [
        "  • Self-contained HTML proof (https://cmux.example.com/",
        "    reports/cmux-v2-record-club/world/proof.html)",
        "",
        "  • The PR (https://github.com/manaflow-ai/cmux/pull/",
        "    85248)",
        "",
        "  • Release notes (https://cmux.example.com/notes/cmux-v2-",
        "    release-candidate.html), then more",
        "",
        "  The CD, MacBooks and iPhones now share one continuous 30",
    ]

    @Test func aURLCodexWrappedShortOfTheEdgeIsFoundWhole() {
        let cases = [(0, "https://cmux.example.com/reports/cmux-v2-record-club/world/proof.html"),
                     (3, "https://github.com/manaflow-ai/cmux/pull/85248"),
                     (6, "https://cmux.example.com/notes/cmux-v2-release-candidate.html")]
        for columns in [58, 60] {
            let finder = TerminalLinkFinder(rows: Self.codexReply, firstRow: 100, columns: columns)
            for (first, url) in cases {
                let head = Self.codexReply[first]
                let start = head.firstIndex(of: "(").map { head.distance(from: head.startIndex, to: $0) + 1 } ?? 0
                for (row, column) in [(first, start + 2), (first, head.count - 2), (first + 1, 5)] {
                    let link = finder.link(row: 100 + row, column: column)
                    #expect(link?.url.absoluteString == url, "\(columns) cols, row \(row) col \(column)")
                    #expect(link?.segments.count == 2, "\(url)")
                }
            }
            // The closing parenthesis and the prose after it are not the link.
            #expect(finder.link(row: 101, column: 48) == nil)
            #expect(finder.link(row: 109, column: 6) == nil)
        }
    }

    @Test func aRowThatEndsShortOfTheEdgeBeforeProseIsNotJoined() {
        // The next word would have fit after the slash: a sentence went on.
        let fits = TerminalLinkFinder(rows: ["  see https://a.io/out/", "  and more"], firstRow: 0, columns: 40)
        #expect(fits.link(row: 0, column: 8)?.segments.count == 1)
        #expect(fits.link(row: 1, column: 3) == nil)
        // It would not have fit, but it reads as prose (no slash, no extension).
        let prose = TerminalLinkFinder(rows: ["see https://cmux.com/", "  documentation."], firstRow: 0, columns: 24)
        #expect(prose.link(row: 0, column: 6)?.url.absoluteString == "https://cmux.com/")
        #expect(prose.link(row: 1, column: 4) == nil)
    }
}
