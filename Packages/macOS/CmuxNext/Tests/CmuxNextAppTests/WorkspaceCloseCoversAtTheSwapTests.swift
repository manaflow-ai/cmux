import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextSidebar
import CmuxNextTestSupport
import CmuxNextWakeupsTestSupport
import Testing

/// A close's swap keeps the closed workspace on screen while the next one has drawn nothing
/// (``WorkspaceCloseWaitsForFirstDrawTests``), but the closed workspace does not stay drawn: its closed tab's content
/// leaves a few frames after the press, when the daemon answers. With the loading cover laid only at the hold's usual
/// limit, the pane showed bare ground (tab row, nothing under it) from that answer to the limit: about 25 refreshes in
/// every take on a built app, load on or off, and only then the cover.
///
/// The cover lies over a close's swap from the swap's own turn when the next workspace has drawn nothing, and stays
/// across a second close that hands the hold on. A switch keeps the cover for its usual limit; a close onto a workspace
/// that shows a picture of itself gets none.
@MainActor @Suite(.serialized, .closesItsWindows) struct WorkspaceCloseCoversAtTheSwapTests {
    typealias Rig = WorkspaceSwitchRedrawHoldTests
    typealias Blank = WorkspaceSwitchNoBlankFrameTests
    typealias Waits = WorkspaceSwitchWaitsForFirstDrawTests
    typealias Close = WorkspaceCloseWaitsForFirstDrawTests

    /// The closed tab's content leaves the closed workspace (the daemon's answer), which the hold still keeps.
    static func closedTabLeaves(_ closed: WorkspaceContentView) {
        for view in closed.subviews { view.removeFromSuperview() }
    }

    /// The count: the turns the pane shows the closed workspace emptied with no loading mark over it (0 wanted; 1 with
    /// the cover laid at the usual limit).
    @Test func aClosesSwapLaysTheCoverInItsOwnTurn() async throws {
        let clock = ManualClock()
        let (window, root, closed) = Waits.window(clock, bound: Waits.bound)
        defer { window.close() }
        let id = Close.id("closed"), answered = Close.press(closing: id)
        defer { answered() }
        let page = Waits.coldPage(), next = Rig.workspace(page)
        root.show(next, replacing: [id])
        Self.closedTabLeaves(closed)
        let bareTurns = Waits.cover(in: root) == nil ? 1 : 0
        #expect(bareTurns == 0, "\(bareTurns) turns showed the emptied closed workspace with no loading mark")
        #expect(root.paintHold.kept === closed && Waits.showsEmpty(next, page) == false)
        page.paint()
        #expect(next.alphaValue == 1 && closed.isHidden && Waits.cover(in: root) == nil, "the cover outlived the draw")
    }

    /// Two closes in a row onto workspaces that have drawn nothing (Cmd-W twice): the second swap hands the hold on, and
    /// the cover stays in that turn, with the first closed workspace kept.
    @Test func aSecondCloseKeepsTheCoverThroughTheHandOff() async throws {
        let clock = ManualClock()
        let (window, root, closed) = Waits.window(clock, bound: Waits.bound)
        defer { window.close() }
        let first = Close.id("closed"), answeredFirst = Close.press(closing: first)
        defer { answeredFirst() }
        let passed = Rig.workspace(Waits.coldPage())
        root.show(passed, replacing: [first])
        Self.closedTabLeaves(closed)
        let second = Close.id("passed"), answeredSecond = Close.press(closing: second)
        defer { answeredSecond() }
        let page = Waits.coldPage(), next = Rig.workspace(page)
        root.show(next, replacing: [second, first])
        let bareTurns = Waits.cover(in: root) == nil ? 1 : 0
        #expect(bareTurns == 0, "the hand-off to the second close left \(bareTurns) turns with no loading mark")
        #expect(root.paintHold.kept === closed && passed.isHidden)
        #expect(root.contentHost.subviews.filter { $0 is PaintHoldWaitCover }.count == 1, "more than one cover lies over the content")
        page.paint()
        #expect(next.alphaValue == 1 && Waits.cover(in: root) == nil)
    }

    /// The cover stays once it lies: past the usual limit there is still one, and the wait keeps its bound.
    @Test func theCoverLaidAtTheSwapIsTheOneThatStaysPastTheUsualLimit() async throws {
        let clock = ManualClock()
        let (window, root, closed) = Waits.window(clock, bound: Waits.bound)
        defer { window.close() }
        let id = Close.id("closed"), answered = Close.press(closing: id)
        defer { answered() }
        let next = Rig.workspace(Waits.coldPage())
        root.show(next, replacing: [id])
        let laid = try #require(Waits.cover(in: root))
        try await Waits.passUsualLimit(clock)
        try await clock.waitForSleeper()
        #expect(Waits.cover(in: root) === laid && root.contentHost.subviews.filter { $0 is PaintHoldWaitCover }.count == 1)
        clock.advance(by: Waits.bound)
        _ = await Blank.settles { next.alphaValue == 1 }
        #expect(next.alphaValue == 1 && closed.isHidden && Waits.cover(in: root) == nil, "the close's wait went past its bound")
    }

    /// Could break: a switch keeps the workspace before with no mark until its usual limit, as before.
    @Test func aSwitchLaysNoCoverBeforeTheUsualLimit() async throws {
        let clock = ManualClock()
        let (window, root, old) = Waits.window(clock, bound: Waits.bound)
        defer { window.close() }
        let next = Rig.workspace(Waits.coldPage())
        root.show(next)
        #expect(Waits.cover(in: root) == nil && root.paintHold.kept === old, "a switch laid the cover at its swap")
        try await clock.waitForSleeper()
        clock.advance(by: Blank.twoFrames(at: 60))
        for _ in 0..<100 { await Task.yield() }
        #expect(Waits.cover(in: root) == nil, "a switch laid the cover at its short limit")
    }

    /// Could break: a close onto a workspace whose chat shows a picture of itself gets no cover and shows after two
    /// frames, as before.
    @Test func aCloseOntoAPicturedWorkspaceLaysNoCover() async throws {
        let clock = ManualClock()
        let (window, root, closed) = Waits.window(clock, bound: Waits.bound)
        defer { window.close() }
        let id = Close.id("closed"), answered = Close.press(closing: id)
        defer { answered() }
        let next = Rig.workspace(Blank.UnpaintedPage())
        root.show(next, replacing: [id])
        #expect(Waits.cover(in: root) == nil, "a close onto a pictured workspace laid the cover")
        try await clock.waitForSleeper()
        clock.advance(by: Blank.twoFrames(at: 60))
        _ = await Blank.settles { next.alphaValue == 1 }
        #expect(next.alphaValue == 1 && closed.isHidden && Waits.cover(in: root) == nil)
    }
}
