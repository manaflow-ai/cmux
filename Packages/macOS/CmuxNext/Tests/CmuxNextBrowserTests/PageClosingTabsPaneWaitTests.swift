@testable import CmuxNextBrowser
import CmuxNextWakeupsTestSupport
import Foundation
import Testing

/// Cmd-W on a pane's last Chromium tab, whose page cannot ask, took the pane out of its layout in the key's turn and
/// asked the page to close in that turn too. The page closed within a renderer round trip, a few frames before the
/// pane's neighbours had moved over it, so one frame showed the pane, its tab and its address row whole with the page
/// area emptied (film of 2026-12-08). The page is now asked once its pane is gone
/// (``PageClosingTabs/askOncePaneIsGone(_:_:)``, ``PageClosingTabs/paneIsGone(_:)``): the counts below are how many
/// times it is asked while the pane still shows (0), once the pane is gone (1), and at the limit for a pane that never
/// goes (1).
@MainActor
struct PageClosingTabsPaneWaitTests {
    private final class Rig {
        let clock = ManualClock()
        var rows: [String] = []
        var asked = 0
        lazy var closing: PageClosingTabs = {
            let closing = PageClosingTabs(journal: { [unowned self] id, event in rows.append("\(id) \(event)") })
            closing.clock = clock
            return closing
        }()

        /// Tab `id` left with the pane it emptied: its page waits for that pane to go.
        func wait(_ id: String = "t1") {
            closing.askOncePaneIsGone(id) { [unowned self] in asked += 1 }
        }

        /// Lets a timer's hop to the main actor run.
        func turn() async { for _ in 0..<50 { await Task.yield() } }

        /// Waits until the page was asked `count` times (a timer's action is on its way), for 2 s at the longest.
        func untilAsked(_ count: Int) async throws {
            for _ in 0..<2_000 where asked < count { try await Task.sleep(for: .milliseconds(1)) }
        }
    }

    @Test func thePageIsAskedZeroTimesWhileItsPaneShowsAndOnceWhenThePaneIsGone() async throws {
        let rig = Rig()
        rig.wait()
        #expect(rig.closing.waitsForPane("t1"))
        try await rig.clock.waitForSleeper()
        await rig.turn()
        #expect(rig.asked == 0, "the page was asked while its pane still showed it")

        rig.closing.paneIsGone("t1")
        #expect(rig.asked == 0, "the page was asked inside the pass that took its pane away")
        try await rig.untilAsked(1)
        #expect(rig.asked == 1)
        #expect(!rig.closing.waitsForPane("t1"))

        // Neither the limit nor a second word that the pane is gone asks again.
        rig.clock.advance(by: PageClosingTabs.paneWait)
        rig.closing.paneIsGone("t1")
        await rig.turn()
        #expect(rig.asked == 1, "the page was asked \(rig.asked) times")
        #expect(rig.rows.first == "t1 page-close waits-for-pane")
        #expect(rig.rows.count == 2 && rig.rows.last?.hasPrefix("t1 page-close asked by=gone ms=") == true, "journalled \(rig.rows)")
    }

    /// A pane that draws no frame (a window nobody sees) never says it is gone: its page does not stay open for it.
    @Test func aPaneThatNeverGoesHasItsPageAskedAtTheLimit() async throws {
        let rig = Rig()
        rig.wait()
        try await rig.clock.waitForSleeper()
        rig.clock.advance(by: PageClosingTabs.paneWait - .milliseconds(1))
        await rig.turn()
        #expect(rig.asked == 0, "the page was asked before the limit")

        rig.clock.advance(by: .milliseconds(1))
        try await rig.untilAsked(1)
        #expect(rig.asked == 1)
        rig.closing.paneIsGone("t1")
        await rig.turn()
        #expect(rig.asked == 1, "a pane gone after the limit had its page asked again")
        #expect(rig.rows.last?.hasPrefix("t1 page-close asked by=limit ms=") == true, "journalled \(rig.rows)")
    }

    /// A second wait for the same tab leaves no page unasked: the first one's is asked as the second begins.
    @Test func aSecondWaitForTheTabAsksTheFirstOnesPageFirst() async throws {
        let rig = Rig()
        rig.wait()
        rig.wait()
        #expect(rig.asked == 1, "the first wait's page was dropped unasked")
        #expect(rig.closing.waitsForPane("t1"))
        rig.closing.paneIsGone("t1")
        try await rig.untilAsked(2)
        #expect(rig.asked == 2)
        #expect(rig.rows.filter { $0.hasPrefix("t1 page-close asked by=") }.map { String($0.split(separator: " ")[3]) } == ["by=again", "by=gone"], "journalled \(rig.rows)")
        // A tab that does not wait: nothing to ask.
        rig.closing.paneIsGone("t2")
        await rig.turn()
        #expect(rig.asked == 2)
    }
}
