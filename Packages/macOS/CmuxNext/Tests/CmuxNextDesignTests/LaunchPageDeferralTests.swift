import CmuxNextDesign
import CmuxNextWakeups
import CmuxNextWakeupsTestSupport
import Testing

/// No page view before the first window frame (startup-tti).
@MainActor
@Suite struct LaunchPageDeferralTests {
    private func gate() -> FirstFrameGate { FirstFrameGate(backstop: DemandTimer(owner: "test", clock: ManualClock())) }

    @Test func pagesWaitForTheFirstFrameThenShowOnceInOrder() async {
        let frame = gate(), pages = LaunchPageDeferral()
        var shown: [String] = [], marks: [String] = []
        pages.bind(frame) { marks.append($0) }
        #expect(pages.defers("p1/chat") { shown.append("chat") })
        #expect(pages.defers("p2/browser") { shown.append("browser") })
        #expect(pages.defers("p1/chat") { shown.append("chat again") }, "a second ask still waits, and shows once")
        #expect(shown.isEmpty)
        #expect(marks == ["pages.deferred_until_frame"])
        frame.open()
        await afterFrame()
        await afterFrame()
        #expect(shown == ["chat", "browser"])
        #expect(marks == ["pages.deferred_until_frame", "launch.deferred_pages_resume", "pages.created"])
        #expect(!pages.defers("p3/page") { shown.append("late") }, "after the frame a page is made at once")
        #expect(shown == ["chat", "browser"])
    }

    private func afterFrame() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            AfterFrameCommit().run { done.resume() }
        }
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
}
