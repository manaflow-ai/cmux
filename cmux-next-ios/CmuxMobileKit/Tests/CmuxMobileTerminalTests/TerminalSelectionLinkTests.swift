import Foundation
import Testing
@testable import CmuxMobileTerminal

/// A selection over any part of a link offers that whole link in the edit menu (Open Link,
/// Copy Link): a fragment, the whole URL, the words around it, a URL a program broke over
/// rows, or an OSC 8 link whose text is any words. Two links, or none: no link rows.
@Suite struct TerminalSelectionLinkTests {
    /// The selection from (`row`, `from`) to (`row`, `to`) inclusive, as the screen spans it.
    private func spans(_ start: TerminalCellPoint, _ end: TerminalCellPoint, columns: Int) -> [(row: Int, columns: Range<Int>)] {
        TerminalTextSelection(anchor: start, head: end).rowSpans(columns: columns)
    }

    private func link(_ rows: [String], columns: Int, firstRow: Int = 0,
                      _ start: TerminalCellPoint, _ end: TerminalCellPoint) -> String? {
        let finder = TerminalLinkFinder(rows: rows, firstRow: firstRow, columns: columns)
        let links = finder.links(touching: spans(start, end, columns: columns))
        return TerminalSelectionLink.resolve(hyperlinks: [], textLinks: links)?.absoluteString
    }

    @Test func aFragmentOfALinkFindsTheWholeLink() {
        let row = ["docs at https://cmux.com/docs/next?tab=ios, see"]
        // "cmux" in the host, "next" in the path, the query's "ios": each one a fragment.
        for (from, to) in [(16, 19), (26, 29), (37, 39), (8, 8)] {
            #expect(link(row, columns: 80, .init(row: 0, column: from), .init(row: 0, column: to))
                    == "https://cmux.com/docs/next?tab=ios", "\(from)-\(to)")
        }
    }

    @Test func theWholeRowWithOneLinkInItFindsTheLink() {
        let row = ["docs at https://cmux.com/docs/next, see"]
        #expect(link(row, columns: 80, .init(row: 0, column: 0), .init(row: 0, column: 79)) == "https://cmux.com/docs/next")
    }

    @Test func trailingPunctuationIsNotPartOfTheLink() {
        for text in ["(see https://a.io/x).", "go to https://a.io/x!", "\"https://a.io/x\",", "https://a.io/x;", "https://a.io/x:"] {
            #expect(link([text], columns: 80, .init(row: 0, column: 0), .init(row: 0, column: 79)) == "https://a.io/x", "\(text)")
        }
        // A parenthesis the URL opened is its own.
        #expect(link(["https://en.wikipedia.org/wiki/Swift_(language)."], columns: 80, .init(row: 0, column: 5), .init(row: 0, column: 5))
                == "https://en.wikipedia.org/wiki/Swift_(language)")
    }

    @Test func aSelectionOfOnlyTheBrokenRowsTailFindsTheWrappedLink() {
        // 20 columns: Claude Code broke the URL at the right edge; the selection holds only
        // part of its second row.
        let rows = ["  ⎿ https://example",
                    ".com/a/b?x=1 done"]
        #expect(link(rows, columns: 19, .init(row: 1, column: 5), .init(row: 1, column: 7)) == "https://example.com/a/b?x=1")
        // And a selection over the row break itself.
        #expect(link(rows, columns: 19, .init(row: 0, column: 15), .init(row: 1, column: 2)) == "https://example.com/a/b?x=1")
    }

    @Test func aLinkTheTerminalSoftWrappedIsJoinedToo() {
        // Ghostty wrapped a long URL at 24 columns (no break of the program's own).
        let rows = ["https://github.com/manaf",
                    "low-ai/cmux/pull/1234"]
        #expect(link(rows, columns: 24, .init(row: 1, column: 12), .init(row: 1, column: 15))
                == "https://github.com/manaflow-ai/cmux/pull/1234")
    }

    @Test func twoLinksOrNoneOfferNoLink() {
        let two = ["a https://a.io and https://b.io"]
        #expect(link(two, columns: 80, .init(row: 0, column: 0), .init(row: 0, column: 79)) == nil)
        // Only one of them selected: that one.
        #expect(link(two, columns: 80, .init(row: 0, column: 20), .init(row: 0, column: 24)) == "https://b.io")
        #expect(link(["just some words here"], columns: 80, .init(row: 0, column: 0), .init(row: 0, column: 79)) == nil)
        // The same link twice is one link.
        #expect(link(["https://a.io https://a.io"], columns: 80, .init(row: 0, column: 0), .init(row: 0, column: 79)) == "https://a.io")
    }

    @Test func aSelectionNextToALinkIsNotOnIt() {
        let row = ["open https://cmux.com now"]
        #expect(link(row, columns: 80, .init(row: 0, column: 0), .init(row: 0, column: 3)) == nil)
        #expect(link(row, columns: 80, .init(row: 0, column: 22), .init(row: 0, column: 24)) == nil)
    }

    @Test func aLongSelectionOffersNoLink() {
        let rows = (0..<20).map { $0 == 10 ? "https://cmux.com" : "row \($0)" }
        let tall = TerminalSelectionLink.resolve(hyperlinks: [], textLinks: TerminalLinkFinder(rows: rows, firstRow: 0, columns: 80)
            .links(touching: spans(.init(row: 0, column: 0), .init(row: 19, column: 79), columns: 80)))
        #expect(tall == nil, "Select All is text to copy")
        #expect(link(rows, columns: 80, .init(row: 8, column: 0), .init(row: 12, column: 79)) == "https://cmux.com")
    }

    @Test func localhostAndLoopbackAddressesAreLinks() {
        #expect(link(["  ➜  Local:   localhost:5173/"], columns: 80, .init(row: 0, column: 17), .init(row: 0, column: 19))
                == "http://localhost:5173/")
        #expect(link(["listening on 127.0.0.1:8080"], columns: 80, .init(row: 0, column: 15), .init(row: 0, column: 15))
                == "http://127.0.0.1:8080")
        #expect(link(["serve [::1]:3000/api."], columns: 80, .init(row: 0, column: 8), .init(row: 0, column: 8))
                == "http://[::1]:3000/api")
        #expect(link(["http://localhost:3000/x"], columns: 80, .init(row: 0, column: 10), .init(row: 0, column: 10))
                == "http://localhost:3000/x")
        // No port: a word, not an address; part of a longer name: not this host.
        #expect(link(["localhost is up"], columns: 80, .init(row: 0, column: 0), .init(row: 0, column: 8)) == nil)
        #expect(link(["mylocalhost:3000"], columns: 80, .init(row: 0, column: 0), .init(row: 0, column: 15)) == nil)
    }

    @Test func absolutePathsAreFileLinksWithoutTheirLineAndColumn() {
        let row = ["error: /Users/me/cmux/Sources/App.swift:120:7: expected"]
        let url = link(row, columns: 80, .init(row: 0, column: 30), .init(row: 0, column: 32))
        #expect(url == URL(fileURLWithPath: "/Users/me/cmux/Sources/App.swift").absoluteString)
        #expect(link(["wrote --out=/tmp/report.html"], columns: 80, .init(row: 0, column: 20), .init(row: 0, column: 20))
                == URL(fileURLWithPath: "/tmp/report.html").absoluteString)
        #expect(link(["file:///etc/hosts"], columns: 80, .init(row: 0, column: 9), .init(row: 0, column: 9))
                == URL(fileURLWithPath: "/etc/hosts").absoluteString)
    }

    @Test func wordsWithSlashesAreNotPaths() {
        // `~/notes.md` is a path now, under the Mac's home folder (T124, TerminalSelectionOpenLinkTests).
        for text in ["and/or", "src/main.rs", "/s", "a // comment", "1/2 done", "~notes/x"] {
            #expect(link([text], columns: 80, .init(row: 0, column: 0), .init(row: 0, column: 79)) == nil, "\(text)")
        }
        // A URL's path is the URL's, not a file.
        #expect(link(["https://a.io/usr/bin"], columns: 80, .init(row: 0, column: 14), .init(row: 0, column: 16)) == "https://a.io/usr/bin")
    }

    @Test func anOSC8LinkWinsOverTheTextItLabels() {
        let label = TerminalLinkFinder(rows: ["see https://cmux.com here"], firstRow: 0, columns: 80)
            .links(touching: [(0, 0..<80)])
        // The program set the link (`ESC ] 8 ; ; URI`): its target, whatever its text says.
        #expect(TerminalSelectionLink.resolve(hyperlinks: ["https://cmux.com/?ref=term"], textLinks: label)?.absoluteString
                == "https://cmux.com/?ref=term")
        #expect(TerminalSelectionLink.resolve(hyperlinks: ["https://a.io", "https://a.io"], textLinks: [])?.absoluteString == "https://a.io")
        // Two OSC 8 links: which one?
        #expect(TerminalSelectionLink.resolve(hyperlinks: ["https://a.io", "https://b.io"], textLinks: []) == nil)
    }

    @Test func onlyPagesAndFilesFromOSC8() {
        #expect(TerminalSelectionLink.hyperlinkURL("https://cmux.com/docs")?.absoluteString == "https://cmux.com/docs")
        // ls --hyperlink: file://HOST/path, the path on the terminal's Mac.
        #expect(TerminalSelectionLink.hyperlinkURL("file://mac.local/Users/me/a.txt") == URL(fileURLWithPath: "/Users/me/a.txt"))
        for uri in ["javascript:alert(1)", "ssh://host", "mailto:a@b.c", "https://", "file:///", "not a url"] {
            #expect(TerminalSelectionLink.hyperlinkURL(uri) == nil, "\(uri)")
        }
        // An OSC 8 link that can't open leaves the text's link.
        let text = TerminalLinkFinder(rows: ["https://cmux.com"], firstRow: 0, columns: 80).links(touching: [(0, 0..<80)])
        #expect(TerminalSelectionLink.resolve(hyperlinks: ["javascript:x"], textLinks: text)?.absoluteString == "https://cmux.com")
    }

    @Test func copyLinkCopiesTheAddressOrThePath() {
        #expect(TerminalSelectionLink.copyText(URL(fileURLWithPath: "/tmp/a b.txt")) == "/tmp/a b.txt")
        #expect(TerminalSelectionLink.copyText(URL(string: "https://cmux.com/x?y=1") ?? URL(fileURLWithPath: "/")) == "https://cmux.com/x?y=1")
    }

    @Test func wideCharactersBeforeALinkKeepItsCells() {
        // "日本 " takes five cells: the link starts at column 5.
        let row = ["日本 https://a.io/x"]
        #expect(link(row, columns: 80, .init(row: 0, column: 5), .init(row: 0, column: 5)) == "https://a.io/x")
        #expect(link(row, columns: 80, .init(row: 0, column: 0), .init(row: 0, column: 3)) == nil)
    }

    @Test func aSelectionOfTheFirstRowOfACodexWrappedPathOffersTheWholePath() {
        // The reported case: a long press on the home folder, the first row of a path Codex
        // wrapped after a `/`, offered only that folder (the directory listing opened).
        let rows = TerminalLinkFinderTests.codexReply
        let full = URL(fileURLWithPath: "/Users/exampleuser/Development/cmux-v2-record-club/world/proof.html").absoluteString
        #expect(link(rows, columns: 58, .init(row: 16, column: 36), .init(row: 16, column: 46)) == full)
        // The file's name on the second row, and a selection over the row break.
        #expect(link(rows, columns: 58, .init(row: 17, column: 44), .init(row: 17, column: 47)) == full)
        #expect(link(rows, columns: 60, .init(row: 16, column: 40), .init(row: 17, column: 8)) == full)
        // An OSC 8 file link the program set still wins over the text.
        let hyperlinked = TerminalSelectionLink.resolve(hyperlinks: ["file://mac.local/Users/me/a-b.html"],
                                                        textLinks: TerminalLinkFinder(rows: rows, firstRow: 0, columns: 58)
                                                            .links(touching: [(16, 30..<40)]))
        #expect(hyperlinked == URL(fileURLWithPath: "/Users/me/a-b.html"))
    }
}
