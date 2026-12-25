import CmuxNextDesign
import CmuxNextWakeups
import CmuxNextWakeupsTestSupport
import Foundation
import Testing

/// No page view before the first window frame (startup-tti).
@MainActor
@Suite struct LaunchPageDeferralTests {
    private func gate() -> FirstFrameGate { FirstFrameGate(backstop: DemandTimer(owner: "test", clock: ManualClock())) }

    @Test func pagesWaitForTheFirstFrameThenShowOnceInOrder() {
        let frame = gate(), pages = LaunchPageDeferral()
        var shown: [String] = [], marks: [String] = []
        pages.bind(frame) { marks.append($0) }
        #expect(pages.defers("p1/chat") { shown.append("chat") })
        #expect(pages.defers("p2/browser") { shown.append("browser") })
        #expect(pages.defers("p1/chat") { shown.append("chat again") }, "a second ask still waits, and shows once")
        #expect(shown.isEmpty)
        #expect(marks == ["pages.deferred_until_frame"])
        frame.open()
        #expect(shown == ["chat", "browser"])
        #expect(marks == ["pages.deferred_until_frame", "pages.created"])
        #expect(!pages.defers("p3/page") { shown.append("late") }, "after the frame a page is made at once")
        #expect(shown == ["chat", "browser"])
    }

    @Test func unboundItDefersNothing() {
        let pages = LaunchPageDeferral()
        #expect(!pages.defers("p1/chat") {})
    }

    @Test func aFrameThatAlreadyCommittedDefersNothing() {
        let frame = gate(), pages = LaunchPageDeferral()
        frame.open()
        pages.bind(frame) { _ in }
        #expect(!pages.defers("p1/chat") {})
    }

    @Test func focusedPriorityPaneRunsFirstAndSecondaryPanesStaggerOnePerTurn() {
        let frame = gate()
        var turns: [@MainActor @Sendable () -> Void] = []
        let pages = LaunchPageDeferral(stagger: true, deliverLater: { turns.append($0) })
        var shown: [String] = [], marks: [String] = []
        pages.bind(frame) { marks.append($0) }

        // Secondary panes register before the focused active pane (arbitrary tree order).
        #expect(pages.defers("p1/browser-left", priority: false) { shown.append("browser-left") })
        #expect(pages.defers("p2/chat-secondary", priority: false) { shown.append("chat-secondary") })
        #expect(pages.defers("p3/chat-focused", priority: true) { shown.append("chat-focused") })
        // Duplicate registration promoting an earlier secondary entry promotes it without duplicating.
        #expect(pages.defers("p2/chat-secondary", priority: true) { shown.append("duplicate") })

        frame.open()
        // Turn 0 (inside firstFrame.open()): ONLY the first prioritized pane runs synchronously.
        #expect(shown == ["chat-secondary"], "first prioritized entry runs immediately on Turn 0")
        #expect(marks == ["pages.deferred_until_frame"], "pages.created waits until staggered entries finish")
        #expect(turns.count == 1)

        // Turn 1: next prioritized entry runs.
        let turn1 = turns.removeFirst()
        turn1()
        #expect(shown == ["chat-secondary", "chat-focused"])
        #expect(marks == ["pages.deferred_until_frame"])
        #expect(turns.count == 1)

        // Turn 2: secondary pane runs and marks pages.created.
        let turn2 = turns.removeFirst()
        turn2()
        #expect(shown == ["chat-secondary", "chat-focused", "browser-left"])
        #expect(marks == ["pages.deferred_until_frame", "pages.created"])
        #expect(turns.isEmpty)
    }

    @Test func staggeredSingleEntryMarksPagesCreatedImmediately() {
        let frame = gate()
        var turns = 0
        let pages = LaunchPageDeferral(stagger: true, deliverLater: { _ in turns += 1 })
        var shown: [String] = [], marks: [String] = []
        pages.bind(frame) { marks.append($0) }
        #expect(pages.defers("p1/focused", priority: true) { shown.append("focused") })
        frame.open()
        #expect(shown == ["focused"])
        #expect(marks == ["pages.deferred_until_frame", "pages.created"])
        #expect(turns == 0)
    }

    @Test func staggeredModeCutsFirstFrameOpenTurnZeroStallByPaneCount() {
        // Deterministic turn-0 stall benchmark: 4 deferred panes each doing 5 ms of simulated page creation.
        let paneCount = 4
        let busyWork: @MainActor () -> Void = {
            let end = CFAbsoluteTimeGetCurrent() + 0.005
            while CFAbsoluteTimeGetCurrent() < end {}
        }

        // Unstaggered baseline (before): all 4 panes block Turn 0 synchronously inside frame.open().
        let frameBefore = gate(), pagesBefore = LaunchPageDeferral(stagger: false)
        pagesBefore.bind(frameBefore) { _ in }
        for i in 0..<paneCount { _ = pagesBefore.defers("p\(i)", priority: i == paneCount - 1, show: busyWork) }
        let t0 = CFAbsoluteTimeGetCurrent()
        frameBefore.open()
        let beforeTurn0Ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000

        // Staggered active-pane-first (after): only the focused pane runs in Turn 0.
        var queued: [@MainActor @Sendable () -> Void] = []
        let frameAfter = gate(), pagesAfter = LaunchPageDeferral(stagger: true, deliverLater: { queued.append($0) })
        pagesAfter.bind(frameAfter) { _ in }
        for i in 0..<paneCount { _ = pagesAfter.defers("p\(i)", priority: i == paneCount - 1, show: busyWork) }
        let t1 = CFAbsoluteTimeGetCurrent()
        frameAfter.open()
        let afterTurn0Ms = (CFAbsoluteTimeGetCurrent() - t1) * 1000

        // Drain queued turns to verify all secondary panes still complete.
        var drained = 0
        while !queued.isEmpty {
            let next = queued.removeFirst()
            next()
            drained += 1
        }
        #expect(drained == paneCount - 1)
        print(String(format: "BENCH LaunchPageDeferral Turn-0 stall (%d panes): unstaggered=%.2f ms, staggered=%.2f ms (%.2fx faster Turn-0)", paneCount, beforeTurn0Ms, afterTurn0Ms, beforeTurn0Ms / max(afterTurn0Ms, 0.001)))
        #expect(afterTurn0Ms < beforeTurn0Ms * 0.6, "staggering must cut Turn-0 stall to a single active pane")
    }
}
