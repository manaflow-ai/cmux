import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextSidebar
import CmuxNextTestSupport
import CmuxNextWakeupsTestSupport
import Testing

/// A close's swap waits for the next workspace's first draw as a switch does (``WorkspaceSwitchWaitsForFirstDrawTests``):
/// the workspace on screen stays, under the loading cover, until the next one drew, ``PanePaintHold/firstDrawLimit`` at
/// most. Ended at the usual limit, a close onto a chat not drawn since launch showed the pane's bare ground until the
/// chat drew (12 to 38 refreshes on a built app under load: a close's reveal, U-45's take). The closed workspace's
/// teardown waits for that hold's end.
///
/// These count, per close, the refreshes the next workspace shows having drawn nothing (0 wanted; 1 with the hold ended
/// at the usual limit), and say when the closed workspace's teardown runs.
@MainActor @Suite(.serialized, .closesItsWindows) struct WorkspaceCloseWaitsForFirstDrawTests {
    typealias Rig = WorkspaceSwitchRedrawHoldTests
    typealias Blank = WorkspaceSwitchNoBlankFrameTests
    typealias Waits = WorkspaceSwitchWaitsForFirstDrawTests

    /// A workspace id no other test lists.
    static func id(_ name: String) -> String { "\(name)-\(UUID().uuidString)" }

    /// The press's own turn puts the workspace in the set of those being closed before the window is asked to show the
    /// next one (`InstantClose.begin`). Returns what the daemon's answer does: it takes the workspace out again.
    static func press(closing id: String) -> () -> Void {
        #expect(ClosingWorkspaces.shared.begin(id, among: [id, Self.id("left")]), "the close was not taken")
        return { ClosingWorkspaces.shared.end(id, refused: false, in: nil) }
    }

    /// The count: Close Workspace on the shown workspace, onto one that has drawn nothing. Past the usual limit the
    /// closed workspace still shows, under the loading cover, and the next one shows when its page paints.
    @Test func aCloseOntoAWorkspaceThatHasDrawnNothingWaitsForItsDraw() async throws {
        let clock = ManualClock()
        let (window, root, closed) = Waits.window(clock, bound: Waits.bound)
        defer { window.close() }
        let id = Self.id("closed"), answered = Self.press(closing: id)
        defer { answered() }
        let page = Waits.coldPage(), next = Rig.workspace(page)
        root.show(next, replacing: [id])
        try await Waits.passUsualLimit(clock)
        try await clock.waitForSleeper()
        let emptyShows = Waits.showsEmpty(next, page) ? 1 : 0
        #expect(emptyShows == 0, "\(emptyShows) closes showed a workspace that had drawn nothing")
        #expect(root.paintHold.kept === closed && Waits.cover(in: root) != nil, "the close did not wait for the next workspace's first draw")
        page.paint()
        #expect(next.alphaValue == 1 && closed.isHidden && Waits.cover(in: root) == nil, "the workspace stayed unseen after its page painted")
    }

    /// The daemon's answer comes during the wait: the closed workspace's teardown waits for the hold's end, which is the
    /// next workspace's draw, not the next turn.
    @Test func aTeardownAskedDuringTheWaitRunsAtTheDraw() async throws {
        let clock = ManualClock()
        let (window, root, closed) = Waits.window(clock, bound: Waits.bound)
        defer { window.close() }
        let id = Self.id("closed"), answered = Self.press(closing: id)
        let page = Waits.coldPage(), next = Rig.workspace(page)
        root.show(next, replacing: [id])
        answered()
        try await Waits.passUsualLimit(clock)
        try await clock.waitForSleeper()
        var tornDown = false
        let waits = closed.deferredPastPaintHold { tornDown = true }
        #expect(waits, "the hold does not keep the closed workspace")
        for _ in 0..<100 { await Task.yield() }
        let emptyShows = Waits.showsEmpty(next, page) ? 1 : 0
        #expect(emptyShows == 0 && !tornDown, "the teardown ended the wait: \(emptyShows) empty shows, torn down \(tornDown)")
        page.paint()
        _ = await Blank.settles { tornDown }
        #expect(tornDown && next.alphaValue == 1, "the closed workspace's teardown did not run at the next workspace's draw")
    }

    /// A close made after a click on a workspace that has drawn nothing, before it showed (his U-45 take: a click, then
    /// Cmd-W): the hold keeps the workspace before the click, and waits for the newest workspace's draw.
    @Test func aCloseOfAWorkspaceThatNeverShowedWaitsForTheNextDraw() async throws {
        let clock = ManualClock()
        let (window, root, old) = Waits.window(clock, bound: Waits.bound)
        defer { window.close() }
        let clicked = Rig.workspace(Waits.coldPage())
        root.show(clicked)
        try await clock.waitForSleeper()
        let id = Self.id("clicked"), answered = Self.press(closing: id)
        defer { answered() }
        let page = Waits.coldPage(), next = Rig.workspace(page)
        root.show(next, replacing: [id, Self.id("old")])
        try await Waits.passUsualLimit(clock)
        try await clock.waitForSleeper()
        let emptyShows = Waits.showsEmpty(next, page) ? 1 : 0
        #expect(emptyShows == 0, "\(emptyShows) closes of a workspace that never showed showed the next one bare")
        #expect(root.paintHold.kept === old && Waits.cover(in: root) != nil && clicked.isHidden)
        page.paint()
        #expect(next.alphaValue == 1 && old.isHidden)
    }

    /// The wait keeps its bound: a next workspace that never draws shows at ``PanePaintHold/firstDrawLimit``, and the
    /// closed workspace goes then.
    @Test func aCloseOntoAWorkspaceThatNeverDrawsEndsAtTheFirstDrawLimit() async throws {
        let clock = ManualClock()
        let (window, root, closed) = Waits.window(clock, bound: Waits.bound)
        defer { window.close() }
        let id = Self.id("closed"), answered = Self.press(closing: id)
        defer { answered() }
        let next = Rig.workspace(Waits.coldPage())
        root.show(next, replacing: [id])
        try await Waits.passUsualLimit(clock)
        try await clock.waitForSleeper()
        clock.advance(by: Waits.bound)
        _ = await Blank.settles { next.alphaValue == 1 }
        #expect(next.alphaValue == 1 && closed.isHidden && root.paintHold.kept == nil && Waits.cover(in: root) == nil,
                "the close's wait went past its bound")
    }

    /// The same through the window's own route (`WindowController.showWorkspace`, which says which workspaces its swap
    /// replaces): with or without the press, the swap waits for b's first draw, and the closed workspace's teardown runs
    /// when b drew.
    @Test(arguments: [true, false]) func throughTheWindowsOwnRouteACloseWaitsAsASwitchDoes(closes: Bool) async throws {
        let fixture = try await AttentionRingTimingTests.open(active: false, bRings: false)
        defer { fixture.close() }
        let controller = fixture.controller, root = controller.root
        controller.showWorkspace(requested: fixture.b.id)
        try await PinnedPageTests.until({ controller.content?.workspace === fixture.b && root.paintHold.kept == nil }, report: { "workspace b never showed" })
        let b = try #require(controller.content)
        controller.showWorkspace(requested: fixture.a.id)
        try await PinnedPageTests.until({ controller.content?.workspace === fixture.a && root.paintHold.kept == nil }, report: { "workspace a never showed again" })
        let a = try #require(controller.content)
        // A page in b that has not painted and has no picture of itself: a chat not shown since launch.
        let page = Blank.UnpaintedPage(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
        page.hasPicture = false
        b.contentView.addSubview(page)
        let clock = ManualClock()
        root.paintHold.clock = clock
        root.paintHold.displayFramesPerSecond = { _ in 60 }
        root.paintHold.firstDrawLimit = Waits.bound
        let answered = closes ? Self.press(closing: fixture.a.id) : {}
        controller.showWorkspace(requested: fixture.b.id)
        answered()
        #expect(root.paintHold.kept === a.contentView, "the window did not keep a while b's page paints")
        try await Waits.passUsualLimit(clock)
        try await clock.waitForSleeper()
        #expect(root.paintHold.kept === a.contentView && Waits.cover(in: root) != nil, "a \(closes ? "close" : "switch") showed a workspace that had drawn nothing")
        page.paint() // the window shows b after its layout pass
        try await PinnedPageTests.until({ root.paintHold.kept == nil }, report: { "b's page painted and the window still kept a" })
    }
}
