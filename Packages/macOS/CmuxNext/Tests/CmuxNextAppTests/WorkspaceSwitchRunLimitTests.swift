import AppKit
import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextTestSupport
import CmuxNextWakeupsTestSupport
import Testing

/// A run of swaps to workspaces that have drawn nothing (a click on a row, then Cmd-W on it, then another) handed the
/// window's hold on at each swap, and each hand-off started the next swap's own limit: the workspace before the run
/// stayed for as long as the swaps kept coming, then the limit again (83 refreshes over two closes in a film).
///
/// The run keeps one limit (``PanePaintHold/limit``) from its first swap: the workspace before stays at most that long,
/// whatever the run does, and the newest swap shows then. These count, per run, the time the workspace before stays.
@MainActor @Suite(.serialized, .closesItsWindows) struct WorkspaceSwitchRunLimitTests {
    typealias Rig = WorkspaceSwitchRedrawHoldTests
    typealias Blank = WorkspaceSwitchNoBlankFrameTests

    /// A page that has drawn nothing and has no picture of itself (a New Tab page made by Cmd-N, not shown yet).
    static func coldPage() -> Blank.UnpaintedPage {
        let page = Blank.UnpaintedPage()
        page.hasPicture = false
        return page
    }

    /// Moves `clock` on by `duration` in the steps the hold sleeps in, letting each deadline (which hops to the main
    /// actor) run before the next is looked for.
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

    /// The count: a second swap 400 ms into the first one's wait. The workspace before stays 500 ms from the run's first
    /// swap (it stayed 900 ms: 400, then the second swap's own 500), and then the second swap's workspace shows; the one
    /// passed over never shows.
    @Test func aRunOfSwapsKeepsTheWorkspaceBeforeOneLimitFromItsFirstSwap() async throws {
        let clock = ManualClock()
        let (window, root) = Blank.root(clock: clock, framesPerSecond: 60)
        defer { window.close() }
        let old = Rig.workspace(NSView())
        Rig.show(old, in: root)
        let first = Self.coldPage(), second = Self.coldPage()
        let a = Rig.workspace(first), b = Rig.workspace(second)
        root.show(a)
        try await Self.pass(.milliseconds(400), on: clock)
        #expect(!old.isHidden && a.alphaValue == 0, "the first swap's workspace showed before the limit")
        // Its two frames passed, so the hold asked its page once to stand in (`stoodIn` counts asks); with no picture it
        // said no, and `a` stayed unseen. Only asks after the hand-off would be the run's.
        let asked = first.stoodIn
        root.show(b)
        #expect(!old.isHidden && old.alphaValue == 1 && b.alphaValue == 0 && a.isHidden, "the second swap left from an empty workspace")
        try await Self.pass(PanePaintHold.limit - .milliseconds(400), on: clock)
        #expect(await Blank.settles { b.alphaValue == 1 && old.isHidden }, "the workspace before stayed past one limit from the run's first swap")
        #expect(a.isHidden && first.picture.isHidden && first.stoodIn == asked, "the workspace passed over showed or stood in")
    }

    /// A swap after the run ended (the newest one showed) starts a run of its own, with the whole limit.
    @Test func aSwapAfterTheRunEndedHasTheWholeLimit() async throws {
        let clock = ManualClock()
        let (window, root) = Blank.root(clock: clock, framesPerSecond: 60)
        defer { window.close() }
        let old = Rig.workspace(NSView())
        Rig.show(old, in: root)
        let a = Rig.workspace(Self.coldPage())
        root.show(a)
        try await Self.pass(PanePaintHold.limit, on: clock)
        #expect(await Blank.settles { a.alphaValue == 1 && old.isHidden }, "the first swap's workspace never showed at its limit")
        let page = Self.coldPage(), b = Rig.workspace(page)
        root.show(b)
        try await Self.pass(.milliseconds(400), on: clock)
        #expect(!a.isHidden && a.alphaValue == 1 && b.alphaValue == 0, "a swap after the run ended got less than the whole limit")
        page.paint()
        #expect(b.alphaValue == 1 && a.isHidden, "the workspace stayed unseen after its page painted")
    }
}
