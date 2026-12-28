import CmuxNextTerminalFind
import Testing

@MainActor
@Suite
struct TerminalFindClearAndStaleCountTests {
    @MainActor final class ScriptedHistory: TerminalFindHistory {
        var pagesByQuery: [String: [TerminalFindPage]]

        init(_ pagesByQuery: [String: [TerminalFindPage]]) {
            self.pagesByQuery = pagesByQuery
        }

        func page(_ request: TerminalFindPageRequest) async throws -> TerminalFindPage {
            pagesByQuery[request.query]?.first
                ?? TerminalFindPage(matches: [], nextBefore: nil, epoch: 1, columns: 80)
        }
    }

    @MainActor final class FakeTarget: TerminalFindTarget {
        let history: (any TerminalFindHistory)?
        var historyFind: (any TerminalFindHistory)? { history }
        var revealSucceeds = true
        var isSelectionPinned = false
        var needles: [String] = []
        var clearSelectionCalls = 0
        var endSearchCalls = 0
        var navigations: [TerminalFindDirection] = []

        init(history: (any TerminalFindHistory)? = nil) {
            self.history = history
        }

        func setSearchNeedle(_ needle: String) { needles.append(needle) }
        func navigateSearch(_ direction: TerminalFindDirection) { navigations.append(direction) }
        func endSearch() { endSearchCalls += 1 }
        func clearSelection() { clearSelectionCalls += 1 }
        func focusTerminal() {}
        func showFindBar() {}
        func revealHistoryMatch(_ match: TerminalFindMatch, columns: Int) -> Bool { revealSucceeds }
    }

    static func match(_ text: String = "needle") -> TerminalFindMatch {
        TerminalFindMatch(startMarker: 10, startColumn: 0, endMarker: 10, endColumn: 5, rowsFromBottom: 10, text: text)
    }

    static func until(_ condition: () -> Bool) async {
        for _ in 0..<300 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    @Test func clearingHistoryQueryClearsFallbackHighlightsAndUnpinnedSelectionWhileStayingOpen() async {
        let history = ScriptedHistory([
            "needle": [TerminalFindPage(matches: [Self.match()], nextBefore: nil, epoch: 1, columns: 80)],
        ])
        let target = FakeTarget(history: history)
        target.revealSucceeds = false // forces Ghostty fallback search needle
        let find = TerminalFindController(target: target)
        find.open()
        find.updateQuery("needle")
        await Self.until { !find.isSearching && find.total == 1 }
        #expect(target.needles == ["needle"])

        find.updateQuery("")

        #expect(find.isPresented, "clearing query must not close the find bar")
        #expect(target.endSearchCalls == 0, "clearing query must not send endSearch which dismisses the bar")
        #expect(target.needles == ["needle", ""], "clearing query must clear Ghostty fallback search highlights")
        #expect(target.clearSelectionCalls == 1, "clearing query must clear unpinned match selection")
        #expect(find.total == nil && find.selected == nil)
        withExtendedLifetime(target) {}
    }

    @Test func clearingQueryPreservesPinnedCopyModeSelection() async {
        let history = ScriptedHistory([
            "needle": [TerminalFindPage(matches: [Self.match()], nextBefore: nil, epoch: 1, columns: 80)],
        ])
        let target = FakeTarget(history: history)
        target.isSelectionPinned = true
        let find = TerminalFindController(target: target)
        find.open()
        find.updateQuery("needle")
        await Self.until { !find.isSearching && find.total == 1 }

        find.updateQuery("")

        #expect(target.needles == [""])
        #expect(target.clearSelectionCalls == 0, "pinned copy-mode selection must not be cleared")
        withExtendedLifetime(target) {}
    }

    @Test func zeroMatchHistorySearchClearsPriorFallbackHighlightsAndSelection() async {
        let history = ScriptedHistory([
            "needle": [TerminalFindPage(matches: [Self.match()], nextBefore: nil, epoch: 1, columns: 80)],
            "missing": [TerminalFindPage(matches: [], nextBefore: nil, epoch: 1, columns: 80)],
        ])
        let target = FakeTarget(history: history)
        target.revealSucceeds = false
        let find = TerminalFindController(target: target)
        find.open()
        find.updateQuery("needle")
        await Self.until { !find.isSearching && find.total == 1 }
        #expect(target.needles == ["needle"])

        find.updateQuery("missing")
        await Self.until { !find.isSearching && find.total == 0 }

        #expect(target.needles == ["needle", ""], "zero-match search must clear prior Ghostty fallback highlights")
        #expect(target.clearSelectionCalls == 1)
        withExtendedLifetime(target) {}
    }

    @Test func lateGhosttyCountsAfterCloseOrClearAreIgnored() {
        let target = FakeTarget(history: nil)
        let find = TerminalFindController(target: target)
        find.open()
        find.updateQuery("err")
        find.receiveTotal(4)
        find.receiveSelected(0)
        #expect(find.total == 4 && find.selected == 0)

        // Clearing query must reject late async Ghostty reports.
        find.updateQuery("")
        find.receiveTotal(4)
        find.receiveSelected(1)
        #expect(find.total == nil && find.selected == nil)

        // Closing bar must also reject late async Ghostty reports.
        find.updateQuery("err")
        find.close()
        find.receiveTotal(7)
        find.receiveSelected(2)
        #expect(find.total == nil && find.selected == nil)
        withExtendedLifetime(target) {}
    }
}
