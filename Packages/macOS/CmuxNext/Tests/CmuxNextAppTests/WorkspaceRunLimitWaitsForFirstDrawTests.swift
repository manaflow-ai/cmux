import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextSidebar
import CmuxNextTestSupport
import CmuxNextWakeupsTestSupport
import Testing

/// A run of swaps keeps the workspace before for one limit from its first swap (``WorkspaceSwitchRunLimitTests``). A swap
/// that came after that limit had nothing of it left, and its hold ended at once, whatever the newest workspace had drawn:
/// a click on a workspace that never drew, then Cmd-W twice, the second more than 500 ms after the click, showed the next
/// chat's bare ground until it drew (31 refreshes in a built app under load), with no loading cover, where a close or a
/// switch on its own waits for the first draw under the cover.
///
/// Past the run's limit the newest swap is judged as any hold at its limit is: a workspace that has drawn nothing waits
/// under the cover for its draw, ``PanePaintHold/firstDrawLimit`` at most; one with a picture shows at once, as before.
@MainActor @Suite(.serialized, .closesItsWindows) struct WorkspaceRunLimitWaitsForFirstDrawTests {
    typealias Rig = WorkspaceSwitchRedrawHoldTests
    typealias Blank = WorkspaceSwitchNoBlankFrameTests
    typealias Waits = WorkspaceSwitchWaitsForFirstDrawTests
    typealias Close = WorkspaceCloseWaitsForFirstDrawTests

    /// Moves `clock` on by `duration` in the steps the hold sleeps in (two frames, then the rest), letting each deadline
    /// (which hops to the main actor) run before the next is looked for.
    static func pass(_ duration: Duration, on clock: ManualClock) async throws {
        let first = Blank.twoFrames(at: 60)
        for _ in 0..<100 { await Task.yield() }
        try await clock.waitForSleeper()
        clock.advance(by: min(first, duration))
        for _ in 0..<100 { await Task.yield() }
        guard duration > first else { return }
        try await clock.waitForSleeper()
        clock.advance(by: duration - first)
        for _ in 0..<100 { await Task.yield() }
    }

    /// The count (his take): a click on a workspace that has drawn nothing, Cmd-W 300 ms later, Cmd-W again 250 ms after
    /// that, onto a chat not drawn since launch. The turns that chat shows having drawn nothing (0 wanted; 1 with the
    /// hold ended at the run's limit).
    @Test func aCloseAfterTheRunsLimitOntoAnUndrawnWorkspaceWaitsUnderTheCover() async throws {
        let clock = ManualClock()
        let (window, root, old) = Waits.window(clock, bound: Waits.bound)
        defer { window.close() }
        let clicked = Rig.workspace(Waits.coldPage())
        root.show(clicked)
        try await Self.pass(.milliseconds(300), on: clock)
        let first = Close.id("clicked"), answeredFirst = Close.press(closing: first)
        defer { answeredFirst() }
        let passed = Rig.workspace(Waits.coldPage())
        root.show(passed, replacing: [first])
        try await Self.pass(.milliseconds(250), on: clock)
        let second = Close.id("passed"), answeredSecond = Close.press(closing: second)
        defer { answeredSecond() }
        let page = Waits.coldPage(), next = Rig.workspace(page)
        root.show(next, replacing: [second])
        for _ in 0..<100 { await Task.yield() }
        try await clock.waitForSleeper()
        let emptyShows = Waits.showsEmpty(next, page) ? 1 : 0
        #expect(emptyShows == 0, "\(emptyShows) closes past the run's limit showed a workspace that had drawn nothing")
        #expect(root.paintHold.kept === old && Waits.cover(in: root) != nil, "the close past the run's limit did not wait under the cover")
        page.paint()
        #expect(await Blank.settles { next.alphaValue == 1 && old.isHidden && Waits.cover(in: root) == nil },
                "the workspace stayed unseen after its page painted")
    }

    /// The same for switches alone: a run past its limit that ends on a workspace that has drawn nothing waits for its draw
    /// under the cover, and the wait keeps its bound.
    @Test func aSwitchAfterTheRunsLimitOntoAnUndrawnWorkspaceWaitsWithinItsBound() async throws {
        let clock = ManualClock()
        let (window, root, old) = Waits.window(clock, bound: Waits.bound)
        defer { window.close() }
        root.show(Rig.workspace(Waits.coldPage()))
        try await Self.pass(.milliseconds(550), on: clock)
        let page = Waits.coldPage(), next = Rig.workspace(page)
        root.show(next)
        try await Waits.passUsualLimit(clock) // a hold without a run limit reaches its own limit here
        try await clock.waitForSleeper()
        #expect(!Waits.showsEmpty(next, page) && root.paintHold.kept === old && Waits.cover(in: root) != nil,
                "a switch past the run's limit showed a workspace that had drawn nothing")
        clock.advance(by: Waits.bound)
        #expect(await Blank.settles { next.alphaValue == 1 && old.isHidden && Waits.cover(in: root) == nil },
                "the wait past the run's limit went past its bound")
    }

    /// Could break: past the run's limit a workspace whose chat shows a picture of itself still shows at once (the run's
    /// limit, as before), with no cover.
    @Test func aSwapAfterTheRunsLimitOntoAPicturedWorkspaceShowsAtOnce() async throws {
        let clock = ManualClock()
        let (window, root, old) = Waits.window(clock, bound: Waits.bound)
        defer { window.close() }
        root.show(Rig.workspace(Waits.coldPage()))
        try await Self.pass(.milliseconds(550), on: clock)
        let page = Blank.UnpaintedPage(), next = Rig.workspace(page)
        root.show(next)
        for _ in 0..<100 { await Task.yield() } // a hold without a run limit ends at its two frames; one past it, now
        clock.advance(by: Blank.twoFrames(at: 60))
        #expect(await Blank.settles { next.alphaValue == 1 && old.isHidden }, "a pictured workspace past the run's limit waited")
        #expect(Waits.cover(in: root) == nil && !page.picture.isHidden)
    }
}
