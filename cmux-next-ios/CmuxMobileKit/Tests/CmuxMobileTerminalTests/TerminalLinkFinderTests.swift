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
        // A file URL is a link but not a web one (a tap leaves it; the selection's menu opens it);
        // a wide character before a link shifts its cells by two.
        let file = TerminalLinkFinder(rows: ["file:///etc/passwd"], firstRow: 0, columns: 80).link(row: 0, column: 5)
        #expect(file?.url == URL(fileURLWithPath: "/etc/passwd"))
        #expect(file?.isWeb == false)
        #expect(TerminalLinkFinder(rows: ["see cmux.com"], firstRow: 0, columns: 80).link(row: 0, column: 6) == nil)
        let finder = TerminalLinkFinder(rows: ["日本 http://a.io/x"], firstRow: 0, columns: 80)
        let link = finder.link(row: 0, column: 6)
        #expect(link?.url.absoluteString == "http://a.io/x")
        #expect(link?.segments == [TerminalLink.Segment(row: 0, start: 5, end: 17)])
        #expect(finder.link(row: 0, column: 1) == nil)
    }

    /// Codex's plain (non-TUI) reply as it reached a 58-column phone, a home folder renamed:
    /// its word wrapper broke each path after a `/` or `-` where the next piece did not fit,
    /// short of the right edge, and hung the rest under the bullet's text.
    static let codexReply = [
        "• The revised campaign is open in your right pane.",
        "",
        "  • 20-second launch film (/Users/exampleuser/Development/",
        "    cmux-v2-record-club/world/cmux-v2.mp4)",
        "",
        "  • 14-second vertical cut (/Users/exampleuser/",
        "    Development/cmux-v2-record-club/world/cmux-v2-",
        "    iphone.mp4)",
        "",
        "  • Interactive gallery and X previews (/Users/",
        "    exampleuser/Development/cmux-v2-record-club/world/",
        "    index.html)",
        "",
        "  • Editable production files (/Users/exampleuser/",
        "    Development/cmux-v2-record-club/world/session.zip)",
        "",
        "  • Self-contained HTML proof (/Users/exampleuser/",
        "    Development/cmux-v2-record-club/world/proof.html)",
        "",
        "  The CD, MacBooks and iPhones now share one continuous 30",
    ]

    @Test func aPathCodexWrappedShortOfTheEdgeIsFoundWhole() {
        let world = "/Users/exampleuser/Development/cmux-v2-record-club/world/"
        // (row of the path's first piece, its rows, the file): every cell of each path, on
        // the phone's 58 columns and on a wider grid than Codex wrapped for.
        let paths = [(2, 2, "cmux-v2.mp4"), (5, 3, "cmux-v2-iphone.mp4"), (9, 3, "index.html"),
                     (13, 2, "session.zip"), (16, 2, "proof.html")]
        for columns in [58, 60] {
            let finder = TerminalLinkFinder(rows: Self.codexReply, firstRow: 100, columns: columns)
            for (first, count, file) in paths {
                for row in first..<(first + count) {
                    let text = Self.codexReply[row]
                    let start = row == first ? (text.firstIndex(of: "(").map { text.distance(from: text.startIndex, to: $0) + 1 } ?? 0) : 4
                    let end = text.count - (row == first + count - 1 ? 2 : 1)
                    for column in [start, (start + end) / 2, end] {
                        let link = finder.link(row: 100 + row, column: column)
                        #expect(link?.url == URL(fileURLWithPath: world + file), "\(columns) cols, row \(row) col \(column)")
                        #expect(link?.segments.count == count, "\(file) spans \(count) rows")
                    }
                }
            }
            // The closing parenthesis and the prose after it are not the path.
            #expect(finder.link(row: 117, column: 52) == nil)
            #expect(finder.link(row: 119, column: 6) == nil)
        }
    }

    @Test func wrappedPathsAndURLsWithDashesDotsAndParenthesesAreJoined() {
        let cases: [([String], Int, String)] = [
            // A wrapper's break after `-` inside a name, then a dotted file.
            (["  see /tmp/my-very-", "    long.name-v1.2.html done"], 28, "file:///tmp/my-very-long.name-v1.2.html"),
            // A web page broken after `/`, with a parenthesis it opened, then a full stop.
            (["  docs: https://en.wikipedia.org/", "    wiki/Swift_(language)."], 37, "https://en.wikipedia.org/wiki/Swift_(language)"),
            // A file URL, then a comma.
            (["  wrote file:///Users/me/reports/", "    results/index.html, open it"], 38, "file:///Users/me/reports/results/index.html"),
            // A pull request broken before its number; a folder closed by the `(` before it.
            (["  PR: https://github.com/manaflow-ai/cmux/pull/", "    85248."], 52, "https://github.com/manaflow-ai/cmux/pull/85248"),
            (["  (in /Users/me/Development/", "    cmux-v2-record-club), done"], 32, "file:///Users/me/Development/cmux-v2-record-club"),
            // Wrapped in parentheses, a line and column after it.
            (["(at /Users/me/cmux/Sources/", "  App.swift:12:5)"], 32, "file:///Users/me/cmux/Sources/App.swift"),
        ]
        for (rows, columns, expected) in cases {
            let finder = TerminalLinkFinder(rows: rows, firstRow: 0, columns: columns)
            #expect(finder.link(row: 0, column: rows[0].count - 2)?.url.absoluteString == expected, "\(rows)")
            #expect(finder.link(row: 1, column: 5)?.url.absoluteString == expected, "\(rows)")
        }
    }

    @Test func aRowThatEndsShortOfTheEdgeBeforeProseIsNotJoined() {
        // The next word would have fit after the slash: a sentence went on, not the path.
        let fits = TerminalLinkFinder(rows: ["  see /tmp/out/", "  and more"], firstRow: 0, columns: 40)
        #expect(fits.link(row: 0, column: 8)?.segments.count == 1)
        #expect(fits.link(row: 1, column: 3) == nil)
        // It would not have fit, but it reads as prose (no slash, no extension).
        let prose = TerminalLinkFinder(rows: ["see https://cmux.com/", "  documentation."], firstRow: 0, columns: 24)
        #expect(prose.link(row: 0, column: 6)?.url.absoluteString == "https://cmux.com/")
        #expect(prose.link(row: 1, column: 4) == nil)
        // A path broken after `-` before words that read as prose (no slash, no extension).
        let words = TerminalLinkFinder(rows: ["see /tmp/a-", "well-known words"], firstRow: 0, columns: 16)
        #expect(words.link(row: 0, column: 6)?.segments.count == 1)
        #expect(words.link(row: 1, column: 2) == nil)
    }
}
