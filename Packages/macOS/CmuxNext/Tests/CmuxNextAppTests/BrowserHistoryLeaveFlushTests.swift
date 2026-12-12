import AppKit
import CmuxNextBrowser
@testable import CmuxNextBrowserHistory
import CmuxNextDaemon
import Foundation
import Testing

/// Leaving the app (Cmd-Tab away), at 200 and at 2,000 live pages. Before, every page's history writer had its own
/// `didResignActive` observer, so each leave measured the scroll of every live page, hidden ones too (a script round
/// trip each) and probed each for private fields: O(live pages) per leave. Now one observer flushes the pages shown
/// now or since the last leave, and the pages with a change not written yet. The test counts the scroll
/// measurements of one leave, never times: the same at both sizes.
@MainActor @Suite(.serialized)
struct BrowserHistoryLeaveFlushTests {
    final class Counts {
        var measured = 0
        var sent = 0
        /// The daemon takes no history (a send answers false).
        var refuses = false
    }

    private static func until(_ fact: () -> Bool) async -> Bool {
        let clock = ContinuousClock(), limit = clock.now.advanced(by: .seconds(60))
        while !fact() {
            guard clock.now < limit else { return false }
            await Task.yield()
        }
        return true
    }

    @Test(.timeLimit(.minutes(3)), arguments: [200, 2_000])
    func oneLeaveMeasuresTheShownPagesOnly(pages: Int) async throws {
        let center = NotificationCenter()
        let counts = Counts()
        let engine = MockBrowserEngine(kind: .cef)
        // No wait for a navigation's write-back (`.zero`); the scroll measure's budget waits for real.
        let sleep: BrowserHistoryWriter.Sleep = { duration in if duration > .zero { try await Task.sleep(for: duration) } }
        let tabs = (0..<pages).map { index in
            let tab = engine.makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://example.com/\(index)")))
            tab.scrollPosition = { counts.measured += 1; return 120 }
            return tab
        }
        // Page 0 is on screen; every other page is hidden.
        let writers = tabs.enumerated().map { index, tab in
            BrowserHistoryWriter(page: tab, recorded: nil, delay: .zero, sleep: sleep, center: center, shown: index == 0,
                                 send: { _ in counts.sent += 1; return true })
        }
        defer { for writer in writers { writer.cancel() } }

        // Each page's first history is written; then only the shown page waits for a leave.
        let settled = await Self.until { counts.sent >= pages && BrowserHistoryLeaveFlush.armedCount(center) == 1 }
        try #require(settled, "fixture: \(counts.sent) of \(pages) first writes, \(BrowserHistoryLeaveFlush.armedCount(center)) pages wait for a leave")

        // ONE leave: the shown page is measured, no hidden one.
        counts.measured = 0
        center.post(name: NSApplication.didResignActiveNotification, object: nil)
        let measuredShown = await Self.until { counts.measured >= 1 && BrowserHistoryLeaveFlush.armedCount(center) == 1 }
        await LargeSessionWindowFixture.drainMain()
        let firstLeave = counts.measured

        // A page shown and hidden again since that leave is measured at the next one, with the shown page.
        writers[1].setShown(true)
        writers[1].setShown(false)
        counts.measured = 0
        center.post(name: NSApplication.didResignActiveNotification, object: nil)
        _ = await Self.until { counts.measured >= 2 }
        await LargeSessionWindowFixture.drainMain()
        let secondLeave = counts.measured

        // And not at the leave after: it stayed hidden.
        counts.measured = 0
        center.post(name: NSApplication.didResignActiveNotification, object: nil)
        _ = await Self.until { counts.measured >= 1 }
        await LargeSessionWindowFixture.drainMain()
        let thirdLeave = counts.measured
        print("history leave flush, \(pages) pages: measured \(firstLeave), then \(secondLeave) (one page shown since), then \(thirdLeave)")

        #expect(measuredShown, "the shown page was not measured when the user left the app")
        #expect(firstLeave == 1, "one leave measured \(firstLeave) pages of \(pages); one is shown")
        #expect(secondLeave == 2, "a leave measured \(secondLeave) pages; one is shown and one was shown since the last leave")
        #expect(thirdLeave == 1, "a leave measured \(thirdLeave) pages; one is shown")
        withExtendedLifetime(tabs) {}
    }

    /// A leave's flush of a page shown and hidden again whose send the daemon refused is tried again at the next
    /// leave: the measured scroll position was not kept anywhere. Before each page had its own observer, every leave
    /// flushed every page, so a refused one was tried again by itself; with one observer for the armed pages, a page
    /// hidden since and with no change since would have left the list after its one try.
    @Test(.timeLimit(.minutes(3)))
    func aRefusedSendIsTriedAgainAtTheNextLeave() async throws {
        let center = NotificationCenter()
        let counts = Counts()
        let engine = MockBrowserEngine(kind: .cef)
        let sleep: BrowserHistoryWriter.Sleep = { duration in if duration > .zero { try await Task.sleep(for: duration) } }
        let tab = engine.makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://example.com/refused")))
        tab.scrollPosition = { counts.measured += 1; return 120 }
        let writer = BrowserHistoryWriter(page: tab, recorded: nil, delay: .zero, sleep: sleep, center: center, shown: false,
                                          send: { _ in counts.sent += 1; return !counts.refuses })
        defer { writer.cancel() }
        let settled = await Self.until { counts.sent >= 1 && BrowserHistoryLeaveFlush.armedCount(center) == 0 }
        try #require(settled, "fixture: \(counts.sent) first writes, \(BrowserHistoryLeaveFlush.armedCount(center)) pages wait for a leave")

        // The page is shown and hidden again; the leave that follows measures it, and the daemon refuses the send.
        writer.setShown(true)
        writer.setShown(false)
        counts.refuses = true
        counts.measured = 0
        counts.sent = 0
        center.post(name: NSApplication.didResignActiveNotification, object: nil)
        let tried = await Self.until { counts.measured >= 1 && counts.sent >= 1 }
        await LargeSessionWindowFixture.drainMain()
        try #require(tried, "fixture: the leave measured \(counts.measured) pages and sent \(counts.sent) histories")
        #expect(BrowserHistoryLeaveFlush.armedCount(center) == 1, "a page whose send was refused no longer waits for a leave")

        // The next leave tries again, and the daemon takes it: the page then waits for no leave.
        counts.refuses = false
        counts.measured = 0
        counts.sent = 0
        center.post(name: NSApplication.didResignActiveNotification, object: nil)
        let again = await Self.until { counts.sent >= 1 && BrowserHistoryLeaveFlush.armedCount(center) == 0 }
        await LargeSessionWindowFixture.drainMain()
        #expect(again, "the leave after a refused send sent \(counts.sent) histories (measured \(counts.measured)); \(BrowserHistoryLeaveFlush.armedCount(center)) pages still wait")
        withExtendedLifetime(tab) {}
    }
}
