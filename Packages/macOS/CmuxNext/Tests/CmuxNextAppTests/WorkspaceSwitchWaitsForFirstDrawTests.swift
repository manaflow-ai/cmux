import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextTestSupport
import CmuxNextWakeupsTestSupport
import Testing

/// A switch to a workspace not shown since launch, whose chat had no picture of itself, kept the workspace before it
/// for the hold's usual limit and then showed the new one as it was: its tab row over the chat's loading cover, for as
/// long as the chat took to draw (seconds under load). A second switch made meanwhile left from that empty pane.
///
/// The window keeps the workspace before until the new one draws (``PanePaintHold/firstDrawLimit``), under a loading
/// mark that takes the pointer. These count, per switch, the turns a workspace is on screen with nothing drawn (0; 1
/// with the limit as it was), and say what ends the wait: the draw, another switch, or its own limit.
@MainActor @Suite(.serialized, .closesItsWindows) struct WorkspaceSwitchWaitsForFirstDrawTests {
    typealias Rig = WorkspaceSwitchRedrawHoldTests
    typealias Blank = WorkspaceSwitchNoBlankFrameTests
    typealias Cold = WorkspaceSwitchWaitsForPanesFirstShowTests

    static let bound: Duration = .seconds(20)

    /// A window that shows a drawn workspace, its swap hold on `clock` with `bound` as its first-draw limit.
    static func window(_ clock: ManualClock, bound: Duration?) -> (NSWindow, WindowRootView, WorkspaceContentView) {
        let (window, root) = Blank.root(clock: clock, framesPerSecond: 60)
        root.paintHold.firstDrawLimit = bound
        let old = Rig.workspace(NSView())
        Rig.show(old, in: root)
        return (window, root, old)
    }

    /// A page that never painted and has no picture of itself: a chat not opened since launch.
    static func coldPage() -> Blank.UnpaintedPage {
        let page = Blank.UnpaintedPage()
        page.hasPicture = false
        return page
    }

    /// Runs the hold's clock to its usual limit: two frames, then the rest of ``PanePaintHold/limit``. Each deadline
    /// hops to the main actor, so the turns it needs are given before the next one is looked for.
    static func passUsualLimit(_ clock: ManualClock) async throws {
        let first = Blank.twoFrames(at: 60)
        try await clock.waitForSleeper()
        clock.advance(by: first)
        for _ in 0..<100 { await Task.yield() }
        try await clock.waitForSleeper()
        clock.advance(by: PanePaintHold.limit - first)
        for _ in 0..<100 { await Task.yield() }
    }

    /// The loading mark's cover over the window's content, while a hold is past its usual limit.
    static func cover(in root: WindowRootView) -> PaintHoldWaitCover? {
        root.contentHost.subviews.lazy.compactMap { $0 as? PaintHoldWaitCover }.first
    }

    /// `view` is on screen and `page` in it has drawn nothing.
    static func showsEmpty(_ view: WorkspaceContentView, _ page: Blank.UnpaintedPage) -> Bool {
        !view.isHidden && view.alphaValue > 0 && page.awaitsFirstPaint
    }

    /// The count: with the limit as it was (`waits` false) the switch shows the workspace with nothing drawn; with the
    /// first-draw limit the workspace before stays, and the new one shows in the turn its page paints.
    @Test(arguments: [false, true]) func aWorkspaceThatHasDrawnNothingIsNotShownAtTheUsualLimit(waits: Bool) async throws {
        let clock = ManualClock()
        let (window, root, old) = Self.window(clock, bound: waits ? Self.bound : nil)
        defer { window.close() }
        let page = Self.coldPage(), new = Rig.workspace(page)
        root.show(new)
        try await Self.passUsualLimit(clock)
        if waits { try await clock.waitForSleeper() } else { _ = await Blank.settles { new.alphaValue == 1 } }
        let emptyShows = Self.showsEmpty(new, page) ? 1 : 0
        #expect(emptyShows == (waits ? 0 : 1), "\(emptyShows) switches showed a workspace that had drawn nothing (waits: \(waits))")
        guard waits else { return }
        #expect(!old.isHidden && old.alphaValue == 1, "the workspace before left at the usual limit")
        page.paint()
        #expect(new.alphaValue == 1 && old.isHidden, "the workspace stayed unseen after its page painted")
        #expect(Self.cover(in: root) == nil, "the loading mark stayed after the workspace showed")
    }

    @Test func aWorkspaceThatNeverDrawsShowsAsItIsAtTheFirstDrawLimit() async throws {
        let clock = ManualClock()
        let (window, root, old) = Self.window(clock, bound: Self.bound)
        defer { window.close() }
        let new = Rig.workspace(Self.coldPage())
        root.show(new)
        try await Self.passUsualLimit(clock)
        try await clock.waitForSleeper()
        clock.advance(by: Self.bound - PanePaintHold.limit - .milliseconds(1))
        for _ in 0..<100 { await Task.yield() }
        #expect(new.alphaValue == 0 && !old.isHidden, "it showed before the first-draw limit")
        clock.advance(by: .milliseconds(1))
        #expect(await Blank.settles { new.alphaValue == 1 && old.isHidden }, "the hold outlived its first-draw limit")
        #expect(Self.cover(in: root) == nil, "the loading mark stayed after the hold's end")
    }

    /// A pane of a workspace not shown since launch gets its view on a later frame; under load that frame can come
    /// after the usual limit.
    @Test func aPaneWithNoViewYetIsWaitedForPastTheUsualLimit() async throws {
        let clock = ManualClock()
        let (window, root, old) = Self.window(clock, bound: Self.bound)
        defer { window.close() }
        let pane = Cold.ColdPane(), cold = Cold.workspace([pane])
        Cold.switchTo(cold, in: root)
        try await Self.passUsualLimit(clock)
        try await clock.waitForSleeper()
        #expect(!Cold.showsAnEmptyPane(cold, [pane]), "the window showed the workspace over a pane with no view yet")
        #expect(!old.isHidden && old.alphaValue == 1, "the workspace before left at the usual limit")
        pane.show(NSView())
        #expect(cold.alphaValue == 1 && old.isHidden, "its pane showed a view with nothing to paint: the workspace shows in that turn")
    }

    /// A page that lay in place when the switch came (a chat made before its workspace was shown) is hidden to its
    /// engine under the clear workspace and draws no frame, so a wait for that frame could only end at its limit. It
    /// is asked to draw out of sight 0 times before the usual limit, as before, and once past it, as a page made
    /// under the hold is; it is back in place in the turn its workspace shows.
    @Test func aPageInPlaceDrawsOutOfSightOncePastTheUsualLimit() async throws {
        let clock = ManualClock()
        let (window, root, old) = Self.window(clock, bound: Self.bound)
        defer { window.close() }
        let page = Cold.UnseenPage(), new = Rig.workspace(page)
        root.show(new)
        try await clock.waitForSleeper()
        #expect(page.askedUnseen == 0, "asked to draw out of sight \(page.askedUnseen) times before the usual limit")
        try await Self.passUsualLimit(clock)
        try await clock.waitForSleeper()
        #expect(page.askedUnseen == 1 && page.broughtBack == 0, "asked to draw out of sight \(page.askedUnseen) times past the usual limit")
        #expect(new.alphaValue == 0 && !old.isHidden, "the workspace showed before its page drew")
        page.paint()
        #expect(page.broughtBack == 1, "the page came back \(page.broughtBack) times in the turn its workspace shows")
        #expect(new.alphaValue == 1 && old.isHidden, "the workspace stayed unseen after its page painted")
    }

    /// Past the usual limit the picture kept is no dead window: the shared loading mark lies over it, and a click on
    /// it reaches that cover, not a tab of the workspace nobody sees yet.
    @Test func pastTheUsualLimitALoadingMarkLiesOverTheKeptWorkspaceAndTakesThePointer() async throws {
        let clock = ManualClock()
        let (window, root, _) = Self.window(clock, bound: Self.bound)
        defer { window.close() }
        let page = Self.coldPage(), new = Rig.workspace(page)
        root.show(new)
        try await clock.waitForSleeper()
        #expect(Self.cover(in: root) == nil, "a loading mark before the usual limit")
        try await Self.passUsualLimit(clock)
        try await clock.waitForSleeper()
        let cover = try #require(Self.cover(in: root), "no loading mark over the kept workspace")
        let host = root.contentHost
        #expect(cover.frame == new.frame && cover.mark.superview === cover)
        let middle = host.convert(NSPoint(x: host.bounds.midX, y: host.bounds.midY), to: host.superview)
        #expect(host.hitTest(middle) === cover, "a click on the kept picture reaches the workspace nobody sees")
        page.paint()
        #expect(Self.cover(in: root) == nil && host.hitTest(middle) !== cover, "the cover outlived the hold")
    }

    /// A click on another row during the wait: one whose workspace needs no frame shows in that turn.
    @Test func aSecondSwitchDuringTheWaitShowsADrawnWorkspaceAtOnce() async throws {
        let clock = ManualClock()
        let (window, root, old) = Self.window(clock, bound: Self.bound)
        defer { window.close() }
        let a = Rig.workspace(Self.coldPage())
        root.show(a)
        try await Self.passUsualLimit(clock)
        try await clock.waitForSleeper()
        let b = Rig.workspace(NSView())
        root.show(b)
        #expect(!b.isHidden && b.alphaValue == 1, "the second switch waited for the first one's page")
        #expect(old.isHidden && a.isHidden, "a workspace switched away from stayed on screen")
        #expect(Self.cover(in: root) == nil, "the loading mark of the wait that ended stayed")
    }

    /// The same click on a row whose workspace has drawn nothing either: the workspace before stays for it, the one
    /// passed over never shows, and the new one shows when it draws.
    @Test func aSecondSwitchToAnotherWorkspaceThatHasDrawnNothingNeverShowsAnEmptyOne() async throws {
        let clock = ManualClock()
        let (window, root, old) = Self.window(clock, bound: Self.bound)
        defer { window.close() }
        let first = Self.coldPage(), second = Self.coldPage()
        let a = Rig.workspace(first), b = Rig.workspace(second)
        root.show(a)
        try await Self.passUsualLimit(clock)
        try await clock.waitForSleeper()
        var emptyShows = 0
        root.show(b)
        if Self.showsEmpty(a, first) || Self.showsEmpty(b, second) { emptyShows += 1 }
        #expect(!old.isHidden && old.alphaValue == 1 && b.alphaValue == 0 && a.isHidden, "the second switch left from an empty workspace")
        #expect(Self.cover(in: root) == nil, "the loading mark of the wait handed on stayed")
        second.paint()
        if Self.showsEmpty(a, first) { emptyShows += 1 }
        #expect(b.alphaValue == 1 && old.isHidden, "the workspace stayed unseen after its page painted")
        #expect(emptyShows == 0, "\(emptyShows) turns showed a workspace that had drawn nothing")
    }

    /// A workspace shown again at another size has its last frame to show: it keeps the usual limit.
    @Test func aWorkspaceThatOnlyRedrawsAtANewSizeKeepsTheUsualLimit() async throws {
        let clock = ManualClock()
        let (window, root) = Blank.root(clock: clock, framesPerSecond: 60)
        root.paintHold.firstDrawLimit = Self.bound
        defer { window.close() }
        let first = Rig.DrawnPage()
        let a = Rig.workspace(first), b = Rig.workspace(Rig.DrawnPage())
        Rig.show(a, in: root)
        Rig.show(b, in: root)
        window.setContentSize(NSSize(width: 1240, height: 700))
        root.layoutSubtreeIfNeeded()
        root.show(a)
        try #require(a.alphaValue == 0 && first.asked == 1, "the workspace did not wait for its page to draw at the new size")
        try await Self.passUsualLimit(clock)
        #expect(await Blank.settles { a.alphaValue == 1 && b.isHidden }, "a redraw at a new size was kept past the usual limit")
        #expect(Self.cover(in: root) == nil, "a loading mark over a workspace that only redraws")
    }

    /// A New Workspace key with nothing made ahead: no reserved workspace, no pooled page, no picture of that screen.
    /// The new workspace's first page is made at the key and has drawn nothing; the window takes it as it takes a
    /// switch (`show(_:)`), and each key of a held run hands the hold on. The count: of three keys, the second one
    /// after the usual limit, how many left a new workspace on screen bare (0; 3 with the limit as it was).
    @Test(arguments: [false, true]) func aNewWorkspaceWhosePageMustBeMadeIsNeverShownBare(waits: Bool) async throws {
        let clock = ManualClock()
        let (window, root, old) = Self.window(clock, bound: waits ? Self.bound : nil)
        defer { window.close() }
        let pages = [Self.coldPage(), Self.coldPage(), Self.coldPage()], made = pages.map { Rig.workspace($0) }
        var bareShows = 0
        for (key, new) in made.enumerated() {
            root.show(new)
            if key == 0 {
                try await Self.passUsualLimit(clock)
                if waits { try await clock.waitForSleeper() } else { _ = await Blank.settles { new.alphaValue == 1 } }
            }
            // Only the workspaces the keys so far put in the window: one not made yet is no bare show.
            if zip(made, pages).prefix(key + 1).contains(where: { Self.showsEmpty($0, $1) }) { bareShows += 1 }
            if waits { #expect(!old.isHidden && old.alphaValue == 1, "the workspace before left at key \(key + 1)") }
        }
        #expect(bareShows == (waits ? 0 : 3), "\(bareShows) of 3 keys left a new workspace on screen with nothing drawn (waits: \(waits))")
        guard waits else { return root.paintHold.cancel() }
        #expect(Self.cover(in: root) == nil, "the loading mark of a wait handed on stayed")
        pages[2].paint()
        #expect(made[2].alphaValue == 1 && old.isHidden, "the new workspace stayed unseen after its page painted")
        #expect(made[0].isHidden && made[1].isHidden, "a workspace passed over showed")
    }

    /// A view that takes the keys, as a pane's focused content does.
    final class KeyTaker: NSView {
        override var acceptsFirstResponder: Bool { true }
    }

    /// Keys during the wait go where they go in any hold: to what holds the keyboard in the workspace that is
    /// selected. The wait does not move them, and its cover refuses the keyboard, so a click on it leaves them too.
    @Test func theWaitLeavesTheKeysWithTheWorkspaceThatIsSelected() async throws {
        let clock = ManualClock()
        let (window, root, _) = Self.window(clock, bound: Self.bound)
        defer { window.close() }
        let page = Self.coldPage(), new = Rig.workspace(page), keys = KeyTaker()
        page.addSubview(keys)
        root.show(new)
        try #require(window.makeFirstResponder(keys), "the selected workspace could not take the keys")
        try await Self.passUsualLimit(clock)
        try await clock.waitForSleeper()
        let cover = try #require(Self.cover(in: root), "no loading mark over the kept workspace")
        #expect(!cover.acceptsFirstResponder && window.firstResponder === keys, "the wait took the keys from the selected workspace")
        page.paint()
        #expect(window.firstResponder === keys, "the keys moved when the workspace showed")
    }

    /// A workspace whose chat keeps a picture of itself shows after two frames, as before: the wait is only for one
    /// with nothing to show.
    @Test func aWorkspaceWithAPictureStillShowsAfterTwoFrames() async throws {
        let clock = ManualClock()
        let (window, root, old) = Self.window(clock, bound: Self.bound)
        defer { window.close() }
        let page = Blank.UnpaintedPage(), new = Rig.workspace(page)
        root.show(new)
        try await clock.waitForSleeper()
        clock.advance(by: Blank.twoFrames(at: 60))
        #expect(await Blank.settles { new.alphaValue == 1 && old.isHidden }, "a workspace with a picture waited past two frames")
        #expect(!page.picture.isHidden && Self.cover(in: root) == nil, "it showed without its picture, or under a loading mark")
    }

    /// A test process keeps the usual limit unless a test sets the first-draw limit: its pages never paint, and every
    /// switch in every suite would wait for that limit.
    @Test func aTestProcessKeepsTheUsualLimitUnlessATestSetsTheFirstDrawLimit() {
        #expect(PanePaintHold.firstDrawDefault == nil)
        #expect(PanePaintHold(owner: "test.first-draw-default", frames: 2).firstDrawLimit == nil)
    }
}
