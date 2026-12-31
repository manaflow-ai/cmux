import AppKit
import CmuxNextTerminalFind
@testable import CmuxNextTerminal
import Foundation
import Testing

/// Cmd-F over the daemon's whole history: a match only in scrollback, far past the screen, is found
/// and scrolled to and selected. The daemon's matching is Rust's (`terminal-find`); these hold the
/// bar's side: paging, the count, stepping and the reveal in Ghostty's own rows.
@MainActor @Suite(.serialized, .closesItsWindows)
struct TerminalFindHistoryTests {
    /// A history that answers from a script, newest page first.
    final class ScriptedHistory: TerminalFindHistory {
        var pages: [TerminalFindPage]
        var requests: [TerminalFindPageRequest] = []

        init(pages: [TerminalFindPage]) { self.pages = pages }

        func page(_ request: TerminalFindPageRequest) async throws -> TerminalFindPage {
            requests.append(request)
            return pages.isEmpty ? TerminalFindPage(matches: [], nextBefore: nil, epoch: 1, columns: 80) : pages.removeFirst()
        }
    }

    final class FakeTarget: TerminalFindTarget {
        let history: ScriptedHistory
        var revealed: [TerminalFindMatch] = []
        init(history: ScriptedHistory) { self.history = history }
        var historyFind: (any TerminalFindHistory)? { history }
        func revealHistoryMatch(_ match: TerminalFindMatch, columns: Int) -> Bool { revealed.append(match); return true }
        func setSearchNeedle(_ needle: String) {}
        func navigateSearch(_ direction: TerminalFindDirection) {}
        func endSearch() {}
        func clearSelection() {}
        var isSelectionPinned: Bool { false }
        func focusTerminal() {}
        func showFindBar() {}
    }

    static func match(_ marker: UInt64, fromBottom: Int) -> TerminalFindMatch {
        TerminalFindMatch(startMarker: marker, startColumn: 0, endMarker: marker, endColumn: 5, rowsFromBottom: fromBottom, text: "needle")
    }

    static func until(_ condition: () -> Bool) async {
        for _ in 0..<300 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    @Test func pagesStreamIntoOneCountAndTheFirstMatchIsRevealed() async {
        let history = ScriptedHistory(pages: [
            TerminalFindPage(matches: [Self.match(9000, fromBottom: 20)], nextBefore: 500, epoch: 3, columns: 80),
            TerminalFindPage(matches: [Self.match(40, fromBottom: 8960)], nextBefore: nil, epoch: 3, columns: 80),
        ])
        let target = FakeTarget(history: history)
        let find = TerminalFindController(target: target)
        find.open()
        find.setOption(\.wholeWord, true) // only a toggled query goes to the daemon
        find.updateQuery("needle")
        await Self.until { !find.isSearching && find.total == 2 }
        #expect(find.count == .position(1, of: 2))
        #expect(target.revealed.first?.rowsFromBottom == 20)
        #expect(history.requests.count == 2 && history.requests[1].before == 500 && history.requests[1].epoch == 3,
                "the second page did not continue from the first's cursor")
        find.navigate(.next)
        #expect(target.revealed.last?.rowsFromBottom == 8960, "stepping did not reach the match in far scrollback")
        #expect(find.count == .position(2, of: 2))
    }

    @Test func anInvalidRegexIsShownInline() async {
        let history = ScriptedHistory(pages: [
            TerminalFindPage(matches: [], nextBefore: nil, epoch: 1, invalidPattern: "unclosed group", columns: 80),
        ])
        let target = FakeTarget(history: history) // the controller holds its target weakly
        let find = TerminalFindController(target: target)
        find.open()
        find.setOption(\.regex, true)
        find.updateQuery("(")
        await Self.until { find.invalidPattern != nil }
        #expect(find.count == .invalidPattern("unclosed group"))
        #expect(history.requests.first?.options.regex == true)
        withExtendedLifetime(target) {}
    }

    /// The live case: 150 lines of output, "needle" on the sixth, far above the screen, found with the
    /// case toggle on. The history reports it by rows from the bottom; the surface must scroll to it and
    /// select its text.
    @Test func aMatchOnlyInScrollbackIsScrolledToAndSelected() async throws {
        let harness = try TerminalFindOpenFocusTests.harness()
        defer { harness.close() }
        let terminal = harness.terminals[0], session = terminal.session
        try #require(harness.window.makeFirstResponder(terminal.session.surfaceView), "the terminal did not take the keyboard")
        var text = ""
        for line in 0..<150 { text += line == 5 ? "line 5 needle here\r\n" : "line \(line)\r\n" }
        terminal.io.send(.output(Data(text.utf8)))
        await Self.until { (session.togglePlaceViewport()?.total ?? 0) >= 150 }
        let viewport = try #require(session.togglePlaceViewport(), "Ghostty reported no scrollbar")
        let screenTop = viewport.top
        let hit = TerminalFindMatch(startMarker: 5, startColumn: 7, endMarker: 5, endColumn: 12,
                                    rowsFromBottom: viewport.total - 5, text: "needle")
        session.historyFind = ScriptedHistory(pages: [TerminalFindPage(matches: [hit], nextBefore: nil, epoch: 1, columns: 80)])
        session.find.open()
        session.find.setOption(\.caseSensitive, true)
        session.find.updateQuery("needle")
        await Self.until { session.find.total == 1 }
        #expect(session.find.count == .position(1, of: 1))
        #expect(TerminalSelection.read(session.surfaceView.surface)?.text == "needle", "the match was not selected")
        // Ghostty reports the scrolled viewport on a later main-actor pass.
        await Self.until { (session.togglePlaceViewport()?.top ?? screenTop) < screenTop }
        let top = try #require(session.togglePlaceViewport()).top
        #expect(top < screenTop && top <= 5, "the view did not scroll up to the match (top \(top), was \(screenTop))")
    }

    /// Lawrence 2026-12-03: "match ghostty colors for cmd f, in all cases". A plain query is Ghostty's own
    /// search even with the daemon's search at hand, so Ghostty draws every match and the selected one in
    /// the theme's search colors, as Ghostty does over whatever a program painted. Before, the daemon took
    /// it and showed the match as a text selection (selection colors) with the other matches unmarked.
    @Test func aPlainQueryIsGhosttysOwnSearchNotASelection() async throws {
        let harness = try TerminalFindOpenFocusTests.harness()
        defer { harness.close() }
        let terminal = harness.terminals[0], session = terminal.session
        terminal.io.send(.output(Data("one needle\r\ntwo needle\r\nthree\r\n".utf8)))
        // Ghostty searches the rows it holds when the needle is set: search after the output lands.
        await Self.until { session.surfaceView.viewportText()?.contains("three") == true }
        try #require(session.surfaceView.viewportText()?.contains("three") == true, "the output did not reach the terminal")
        let history = ScriptedHistory(pages: [TerminalFindPage(matches: [Self.match(1, fromBottom: 2)], nextBefore: nil, epoch: 1,
                                                                columns: 80)])
        session.historyFind = history
        session.find.open()
        session.find.updateQuery("needle")
        await Self.until { session.find.selected != nil }
        try #require(session.find.selected != nil, "Ghostty's search selected no match")
        #expect(session.find.count == .position(1, of: 2), "Ghostty's search did not count and select the matches")
        #expect(history.requests.isEmpty, "a plain query went to the daemon")
        #expect((TerminalSelection.read(session.surfaceView.surface)?.text ?? "").isEmpty,
                "the match was drawn as a text selection, in the selection colors")
        // A toggle hands the query to the daemon; turning it off again gives it back to Ghostty.
        session.find.setOption(\.caseSensitive, true)
        await Self.until { !history.requests.isEmpty }
        try #require(!history.requests.isEmpty, "a toggled query did not go to the daemon")
        session.find.setOption(\.caseSensitive, false)
        await Self.until { session.find.selected != nil && !session.find.searchesHistory }
        try #require(session.find.selected != nil, "Ghostty's search took no query back")
        #expect(session.find.count == .position(1, of: 2))
        #expect((TerminalSelection.read(session.surfaceView.surface)?.text ?? "").isEmpty,
                "the daemon's selection stayed after its search ended")
    }
}
