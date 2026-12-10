import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextSidebar
import CmuxNextTestSupport
import CmuxNextWakeupsTestSupport
import Testing

/// The window keeps the workspace before one that has drawn nothing until that one draws
/// (``WorkspaceSwitchWaitsForFirstDrawTests``). A close is not a switch: a closed workspace's content must not stay on
/// screen, nor its teardown wait, for as long as the next workspace takes to draw. A hold that a close made, or that
/// keeps a workspace going for good, ends at its usual limit, as every hold did before that rule; a switch made after
/// it waits for its draw again.
///
/// These count, per close, the turns past the usual limit with the workspace before still on screen (0; 1 without the
/// rule), and say when the closed workspace's teardown ran.
@MainActor @Suite(.serialized, .closesItsWindows) struct WorkspaceCloseEndsHoldAtUsualLimitTests {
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

    /// How many of `views` are still on screen: the count of workspaces a hold kept past the usual limit.
    static func onScreen(_ views: WorkspaceContentView...) -> Int { views.filter { !$0.isHidden && $0.alphaValue > 0 }.count }

    /// The count: Close Workspace on the shown workspace, onto one that has drawn nothing. The closed workspace leaves
    /// at the usual limit, as shipped, and nothing waits for the next one's draw; its teardown, asked when the daemon
    /// answers, then runs at once.
    @Test func aCloseOntoAWorkspaceThatHasDrawnNothingEndsTheHoldAtTheUsualLimit() async throws {
        let clock = ManualClock()
        let (window, root, closed) = Waits.window(clock, bound: Waits.bound)
        defer { window.close() }
        let id = Self.id("closed"), answered = Self.press(closing: id)
        defer { answered() }
        let page = Waits.coldPage(), next = Rig.workspace(page)
        root.show(next, replacing: [id])
        #expect(root.paintHold.kept === closed, "the closed workspace left before the usual limit")
        try await Waits.passUsualLimit(clock)
        _ = await Blank.settles { next.alphaValue == 1 }
        let keptPast = Self.onScreen(closed)
        #expect(keptPast == 0, "\(keptPast) closes kept the closed workspace on screen past the usual limit")
        #expect(next.alphaValue == 1 && Waits.cover(in: root) == nil && root.paintHold.kept == nil, "the hold went on past the usual limit")
        var tornDown = false
        let waits = closed.deferredPastPaintHold { tornDown = true }
        #expect(!waits && !tornDown, "the closed workspace's teardown still waits for a hold")
    }

    /// The daemon's answer comes before the usual limit: the closed workspace's teardown waits for the hold's end, as
    /// it always did, and runs at the usual limit, not when the next workspace draws. No set of closing workspaces is
    /// needed for it: a workspace another client closed is torn down the same way.
    @Test func aTeardownAskedBeforeTheUsualLimitRunsAtIt() async throws {
        let clock = ManualClock()
        let (window, root, closed) = Waits.window(clock, bound: Waits.bound)
        defer { window.close() }
        let next = Rig.workspace(Waits.coldPage())
        root.show(next)
        try await clock.waitForSleeper()
        var tornDown = false
        let waits = closed.deferredPastPaintHold { tornDown = true }
        #expect(waits, "the hold does not keep the closed workspace")
        #expect(!tornDown && root.paintHold.kept === closed, "the closed workspace was torn down under the incoming one")
        try await Waits.passUsualLimit(clock)
        _ = await Blank.settles { tornDown }
        let keptPast = Self.onScreen(closed)
        #expect(keptPast == 0 && tornDown, "\(keptPast) workspaces going for good stayed past the usual limit (torn down: \(tornDown))")
        #expect(next.alphaValue == 1 && Waits.cover(in: root) == nil)
    }

    /// A switch made while the hold keeps a workspace going for good hands the hold on: the kept workspace is still
    /// the closed one, so that hold ends at its usual limit too, whatever the newest workspace has drawn.
    @Test func aWorkspaceGoingForGoodLeavesAtTheUsualLimitThroughALaterSwitch() async throws {
        let clock = ManualClock()
        let (window, root, closed) = Waits.window(clock, bound: Waits.bound)
        defer { window.close() }
        let first = Rig.workspace(Waits.coldPage())
        root.show(first)
        try await clock.waitForSleeper()
        var tornDown = false
        let waits = closed.deferredPastPaintHold { tornDown = true }
        #expect(waits, "the hold does not keep the closed workspace")
        let second = Rig.workspace(Waits.coldPage())
        root.show(second)
        #expect(root.paintHold.kept === closed && !tornDown, "the hand-on let the closed workspace go")
        try await Waits.passUsualLimit(clock)
        _ = await Blank.settles { tornDown }
        let keptPast = Self.onScreen(closed)
        #expect(keptPast == 0 && tornDown, "\(keptPast) workspaces going for good stayed past the usual limit of a later switch")
        #expect(second.alphaValue == 1 && Self.onScreen(first) == 0 && Waits.cover(in: root) == nil)
    }

    /// The kept workspace is closed while the window already waits past the usual limit (its row's close button, or
    /// another client): the wait ends in the next turn and the teardown runs with it, without the clock moving.
    @Test func aTeardownAskedDuringTheWaitEndsItInTheNextTurn() async throws {
        let clock = ManualClock()
        let (window, root, closed) = Waits.window(clock, bound: Waits.bound)
        defer { window.close() }
        let next = Rig.workspace(Waits.coldPage())
        root.show(next)
        try await Waits.passUsualLimit(clock)
        try await clock.waitForSleeper()
        #expect(root.paintHold.kept === closed && Waits.cover(in: root) != nil, "the switch did not wait for the workspace's first draw")
        var tornDown = false
        let waits = closed.deferredPastPaintHold { tornDown = true }
        #expect(waits, "the hold does not keep the closed workspace")
        _ = await Blank.settles { tornDown }
        let keptPast = Self.onScreen(closed)
        #expect(keptPast == 0 && tornDown, "\(keptPast) closed workspaces stayed on screen for the next one's draw (torn down: \(tornDown))")
        #expect(next.alphaValue == 1 && Waits.cover(in: root) == nil)
    }

    /// A click on a workspace that has drawn nothing, then Close Workspace before it showed: the swap the close makes
    /// replaces the closing workspace, which never showed, while the hold keeps the one before it. That hold ends at the
    /// usual limit, as shipped.
    @Test func aCloseOfAWorkspaceThatNeverShowedEndsTheHoldAtTheUsualLimit() async throws {
        let clock = ManualClock()
        let (window, root, old) = Waits.window(clock, bound: Waits.bound)
        defer { window.close() }
        let clicked = Rig.workspace(Waits.coldPage())
        root.show(clicked)
        try await clock.waitForSleeper()
        let id = Self.id("clicked"), answered = Self.press(closing: id)
        defer { answered() }
        let next = Rig.workspace(Waits.coldPage())
        root.show(next, replacing: [id, Self.id("old")])
        #expect(root.paintHold.kept === old, "the hold let the workspace before go at the close")
        try await Waits.passUsualLimit(clock)
        _ = await Blank.settles { next.alphaValue == 1 }
        let keptPast = Self.onScreen(old, clicked)
        #expect(keptPast == 0, "\(keptPast) workspaces stayed on screen past the usual limit of a close's swap")
        #expect(next.alphaValue == 1 && Waits.cover(in: root) == nil)
    }

    /// Only the close's own swap ends at the usual limit. A click on another workspace after it is a switch again, and
    /// so is one made while some other workspace is still being closed: each waits for its workspace's first draw.
    @Test func aSwitchAfterAClosesSwapWaitsForItsDrawAgain() async throws {
        let clock = ManualClock()
        let (window, root, old) = Waits.window(clock, bound: Waits.bound)
        defer { window.close() }
        let clicked = Rig.workspace(Waits.coldPage())
        root.show(clicked)
        try await clock.waitForSleeper()
        let id = Self.id("clicked"), answered = Self.press(closing: id)
        defer { answered() }
        root.show(Rig.workspace(Waits.coldPage()), replacing: [id, Self.id("old")])
        let page = Waits.coldPage(), switched = Rig.workspace(page)
        root.show(switched, replacing: [Self.id("next"), Self.id("old")])
        try await Waits.passUsualLimit(clock)
        try await clock.waitForSleeper()
        let emptyShows = Waits.showsEmpty(switched, page) ? 1 : 0
        #expect(emptyShows == 0, "\(emptyShows) switches made after a close showed a workspace that had drawn nothing")
        #expect(root.paintHold.kept === old && Waits.cover(in: root) != nil, "the switch did not wait for its workspace's first draw")
        page.paint()
        #expect(switched.alphaValue == 1 && Self.onScreen(old) == 0, "the workspace stayed unseen after its page painted")
    }

    /// The same through the window's own route (`WindowController.showWorkspace`, which says which workspaces its swap
    /// replaces). After the press put the shown workspace in the set of those being closed, the hold ends at the usual
    /// limit and the closed workspace's teardown then waits for nothing. Without the press the same swap is a switch, and waits.
    @Test(arguments: [true, false]) func throughTheWindowsOwnRouteOnlyAClosesSwapEndsAtTheUsualLimit(closes: Bool) async throws {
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
        // The press and the swap it makes are one turn; the daemon's answer then takes the workspace out of the set.
        let answered = closes ? Self.press(closing: fixture.a.id) : {}
        controller.showWorkspace(requested: fixture.b.id)
        answered()
        #expect(root.paintHold.kept === a.contentView, "the window did not keep a while b's page paints")
        guard closes else {
            try await Waits.passUsualLimit(clock)
            try await clock.waitForSleeper()
            #expect(root.paintHold.kept === a.contentView && Waits.cover(in: root) != nil, "a switch showed a workspace that had drawn nothing")
            page.paint() // the window shows b after its layout pass
            return try await PinnedPageTests.until({ root.paintHold.kept == nil }, report: { "b's page painted and the window still kept a" })
        }
        try await Waits.passUsualLimit(clock)
        _ = await Blank.settles { root.paintHold.kept == nil }
        #expect(root.paintHold.kept == nil && Waits.cover(in: root) == nil && a.contentView.isHidden, "the closed workspace stayed on screen past the usual limit")
        // The daemon's answer: the window lets the closed workspace go, and no hold makes its teardown wait.
        let parked = controller.parked.removeValue(forKey: fixture.a.id)
        #expect(parked === a, "the closed workspace is not parked")
        a.teardown()
        #expect(a.contentView.superview == nil, "the closed workspace's teardown waits for a hold that ended")
    }
}
