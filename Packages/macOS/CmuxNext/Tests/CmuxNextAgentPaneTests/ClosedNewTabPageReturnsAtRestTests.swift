import AppKit
@testable import CmuxNextAgentPane
import CmuxNextPages
import CmuxNextTestSupport
import CmuxNextWakeups
import CmuxNextWakeupsTestSupport
import Testing

/// What a Close Tab of an untouched New Tab page does to that page in the key's own turn, by count
/// (`AgentPaneSpareReturns.Counts`, `PageOffscreenParking.Counts`).
///
/// Before: the pane's strip update moved the page into the pool's parking view (a view far outside the window
/// content), and the tab's release gave it the spare's context and its place in the pool's queue, both in the close's
/// own turn. That is a move and a layout of a page nobody sees: two layouts of the page in the parking view per close,
/// and 20 to 30 ms more at the end of the key's turn in a large session.
///
/// The rule now: the close's turn and the release's turn move no page and lay none out, however many pages close
/// before the app rests. The page waits where its pane left it, hidden. One page a turn becomes a spare: in a turn at
/// rest, or when its caller needs a page at once (the pool's warm, a New Tab key that finds no page ready).
@MainActor @Suite(.serialized, .closesItsWindows) struct ClosedNewTabPageReturnsAtRestTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    /// A window with a view that stands in for a pane's content area, the pool's parking view beside it, and the
    /// pool's side played by the test: which pages it was handed as spares, and whether it has room.
    @MainActor private final class Rig {
        static let quiet = Duration.milliseconds(750)
        static let size = CGSize(width: 600, height: 400)

        let turns = ParkedTurnsRig()
        let window: NSWindow
        let content: NSView
        /// Stands in for the content area of the pane that showed the closed pages.
        let pane = NSView(frame: NSRect(origin: .zero, size: Rig.size))
        let parking = PageOffscreenParking()
        /// The pages the pool was handed as spares (`Host.returned`), oldest first.
        var spares: [AgentPaneView] = []
        /// Whether the pool has room for a page when its turn comes.
        var room = true
        private var made: [AgentPaneView] = []
        private(set) lazy var parked = AgentPaneParkedSpares(parking: parking, frames: AgentPaneNewTabFrame(), on: turns.work, clock: turns.clock, host: .init(
            size: { Rig.size }, busy: { false }, inputs: { 0 }, views: { [unowned self] in self.spares }, splits: { _ in nil },
            returned: { [unowned self] view in
                guard self.room else { return false }
                self.spares.append(view)
                return true
            }))

        init() {
            _ = NSApplication.shared
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 900), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            content = NSView(frame: NSRect(x: 0, y: 0, width: 1200, height: 900))
            window.contentView = content
            content.addSubview(pane)
            parked.quiet = Rig.quiet
            parked.park(in: content, forPage: true)
        }

        /// An untouched New Tab page that the pane showed and then hid, as its strip update does for the tab that
        /// follows a close (`PaneContentView.retire`).
        func closedPage() throws -> AgentPaneView {
            let file = try #require(AgentPageTestRoot.page)
            let page = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent)),
                                                  source: .bundled(file), pageHost: false))
            page.frame = pane.bounds
            pane.addSubview(page)
            page.model.markPainted()
            page.isHidden = true
            made.append(page)
            return page
        }

        /// The close's own turn for `page`: its pane's strip update asks the pool to keep it, then its tab's release
        /// comes, as the app passes it on (at rest).
        func close(_ page: AgentPaneView) -> Bool {
            parked.returns.keep(page, in: parking, of: window, moving: false) && parked.released(page, atRest: true)
        }

        /// The app rested: the pool's wait ends and its turns run, each in a frame. First the wait's own timer must
        /// sleep on the clock (its deadline is read when its task starts). The keep of the pages over the pool's
        /// capacity sleeps on the same clock, 30 s: the wait's timer is the one that is due within `quiet`.
        func rest() async throws {
            let due = turns.clock.now.advanced(by: Rig.quiet)
            for _ in 0..<1_000_000 where !turns.clock.sleeperDeadlines.contains(where: { $0 <= due }) { await Task.yield() }
            try #require(turns.clock.sleeperDeadlines.contains { $0 <= due }, "fixture: the pool's wait has no timer on the clock")
            turns.clock.advance(by: Rig.quiet)
            try await turns.runQueued()
        }

        func tearDown() {
            parked.forget()
            parked.returns.dropAll(in: parking)
            made.forEach { $0.close() }
            window.close()
        }
    }

    /// The count: `closes` pages close one after the other with no rest between them. In those turns: no page moved,
    /// none in the parking view, none laid out there, none handed to the pool. Then one page a rest.
    @Test(arguments: [1, 3, 12]) func aCloseAndItsReleaseMoveNoPageAndLayNoneOut(closes: Int) async throws {
        let rig = Rig()
        defer { rig.tearDown() }
        let before = rig.parking.counts, held = rig.parking.subviews.count
        var pages: [AgentPaneView] = []
        for close in 1...closes {
            let page = try rig.closedPage()
            pages.append(page)
            try #require(rig.close(page), "fixture: close \(close): the page was not kept")
        }
        // The layout pass that ends the key's turn.
        rig.content.layoutSubtreeIfNeeded()
        let moved = pages.filter { $0.superview !== rig.pane }.count
        #expect(moved == 0, "\(moved) of \(closes) closed pages were moved in the close's own turn")
        #expect(rig.parking.subviews.count == held, "\(rig.parking.subviews.count - held) pages joined the parking view in the close's own turn")
        #expect(rig.parking.counts == before, "the closes laid out or sized a page out of sight: \(rig.parking.counts) after \(before)")
        #expect(rig.spares.isEmpty, "\(rig.spares.count) pages were handed to the pool in the close's own turn")
        let counts = rig.parked.returns.counts
        #expect(counts.noted == closes && counts.released == closes, "\(counts)")
        #expect(counts.movedNow == 0 && counts.settled == 0 && counts.movedAtSettle == 0 && counts.left == 0, "\(counts)")
        #expect(rig.parked.returns.pending() == closes)
        #expect(pages.allSatisfy { rig.parked.returns.holds($0) && $0.isHidden }, "a closed page is not held, or shows")

        // The frames after the close: still nothing, and no frame is asked for.
        await rig.turns.frames(8)
        #expect(rig.spares.isEmpty && !rig.turns.asking, "a page came back, or a frame was asked for, before the app rested")

        // The app rests: the oldest page comes back, and each one after it in a turn of its own after a rest.
        for turn in 1...closes {
            try await rig.rest()
            try #require(rig.spares.count == turn, "rest \(turn): the pool holds \(rig.spares.count) pages")
            #expect(rig.spares.last === pages[turn - 1], "rest \(turn): the pages came back out of order")
            #expect(pages[turn - 1].superview === rig.parking, "rest \(turn): the page that came back is not in the parking view")
            let waiting = pages.dropFirst(turn).filter { $0.superview === rig.pane }.count
            #expect(waiting == closes - turn, "rest \(turn): \(closes - turn - waiting) pages moved before their turn")
        }
        let after = rig.parked.returns.counts
        #expect(after.settled == closes && after.movedAtSettle == closes && after.left == 0 && rig.parked.returns.pending() == 0, "\(after)")
    }

    /// A New Tab key that finds no page ready takes the page that waits, in the key's turn (the pool calls
    /// `settleReturned` before it looks in its queue): the person gets a loaded page, not a cold one. The turn at
    /// rest that follows finds nothing to do.
    @Test func aKeyThatFindsNoPageReadyTakesThePageThatWaits() async throws {
        let rig = Rig()
        defer { rig.tearDown() }
        let page = try rig.closedPage()
        try #require(rig.close(page), "fixture: the page was not kept")
        try #require(rig.spares.isEmpty && page.superview === rig.pane, "fixture: the page came back in the close's turn")

        rig.parked.settleReturned()
        #expect(rig.spares.count == 1 && rig.spares.first === page, "the key found no page: \(rig.parked.returns.counts)")
        #expect(page.superview === rig.parking, "the page the key takes is not in the parking view")
        #expect(rig.parked.returns.pending() == 0 && !rig.parked.returns.holds(page))

        try await rig.rest()
        #expect(rig.spares.count == 1, "the turn at rest handed the page out a second time")
        #expect(rig.parked.returns.counts.settled == 1)
    }

    /// A pane that goes away moves its closed page at once: the page would leave the window with the pane. One that
    /// already waited in that pane moves then, too.
    @Test func aPaneThatGoesAwayMovesItsPageAtOnce() async throws {
        let rig = Rig()
        defer { rig.tearDown() }
        let shown = try rig.closedPage(), waited = try rig.closedPage()
        #expect(rig.parked.returns.keep(waited, in: rig.parking, of: rig.window, moving: false))
        try #require(waited.superview === rig.pane, "fixture: the page moved at its close")

        #expect(rig.parked.returns.keep(shown, in: rig.parking, of: rig.window, moving: true))
        #expect(rig.parked.returns.keep(waited, in: rig.parking, of: rig.window, moving: true))
        #expect(shown.superview === rig.parking && waited.superview === rig.parking, "a page stayed in a pane that goes away")
        #expect(rig.parked.returns.holds(shown) && rig.parked.returns.holds(waited))
        #expect(rig.parked.returns.counts.movedNow == 2 && rig.parked.returns.counts.noted == 1, "\(rig.parked.returns.counts)")

        // Their releases, then a rest: the first comes back with no further move.
        #expect(rig.parked.released(shown, atRest: true) && rig.parked.released(waited, atRest: true))
        try await rig.rest()
        #expect(rig.spares.count == 1 && rig.parked.returns.counts.movedAtSettle == 0, "\(rig.parked.returns.counts)")
    }

    /// The order of a Close Tab on a pane's only tab (a closed split), and of a tab closed from elsewhere while its
    /// pane shows it: the tab's release comes while the pane still shows the page, and the pane removes its content
    /// right after, asking nobody (`PaneContentView.detachContent`). The page moves into the parking view at its
    /// release, so the window still holds it when the pane lets go, and its turn at rest makes it a spare with no
    /// further move.
    ///
    /// When the release only marked such a page, the pane's removal took it out of the window: it was closed and the
    /// pool made another, where a page that came back had been kept before (by count on a running copy:
    /// `returns_released` +1, `returns_moved_now` +0, one page fewer).
    @Test func aPageItsPaneStillShowsAtItsReleaseMovesThenAndIsKept() async throws {
        let rig = Rig()
        defer { rig.tearDown() }
        let page = try rig.closedPage()
        page.isHidden = false // no strip update came before the release: its pane still shows it
        let before = rig.parking.subviews.count

        #expect(rig.parked.released(page, atRest: true), "the pool refused a page of its own window")
        #expect(page.superview === rig.parking, "a page its pane still showed at its release was left in that pane")
        // What its pane does next: it removes its content, if it still holds it.
        if page.superview === rig.pane { page.removeFromSuperview() }
        #expect(page.window === rig.window, "the page left the window with its pane's content")
        #expect(rig.parking.subviews.count == before + 1)
        let counts = rig.parked.returns.counts
        #expect(counts.released == 1 && counts.movedNow == 1 && counts.noted == 0 && counts.settled == 0, "\(counts)")
        #expect(rig.spares.isEmpty, "the release's own turn handed the page to the pool")
        #expect(rig.parked.returns.pending() == 1 && rig.parked.returns.holds(page), "the pool does not hold the page for its turn")

        try await rig.rest()
        #expect(rig.spares.count == 1 && rig.spares.first === page, "the page did not come back at rest")
        #expect(!page.model.pageClosed && page.superview === rig.parking, "the page was closed, or is not in the parking view")
        let after = rig.parked.returns.counts
        #expect(after.settled == 1 && after.movedAtSettle == 0 && after.movedNow == 1 && after.left == 0, "\(after)")
    }

    /// A page that a person used while it waited is closed in its turn, and so is one that is in no window by then:
    /// neither becomes a spare.
    @Test func aPageUsedOrGoneByItsTurnIsClosed() async throws {
        let rig = Rig()
        defer { rig.tearDown() }
        let used = try rig.closedPage(), gone = try rig.closedPage(), good = try rig.closedPage()
        for page in [used, gone, good] { try #require(rig.close(page), "fixture: a page was not kept") }
        used.model.hostTouch.mark("key")
        gone.removeFromSuperview()

        rig.parked.settleReturned()
        #expect(rig.spares.count == 1 && rig.spares.first === good, "the pool was handed \(rig.spares.count) pages")
        #expect(used.model.pageClosed && gone.model.pageClosed, "a page that was used, or left the window, was not closed")
        #expect(used.superview == nil, "the used page is still in the window")
        #expect(!good.model.pageClosed && good.superview === rig.parking)
        #expect(rig.parked.returns.counts.left == 2 && rig.parked.returns.counts.settled == 1, "\(rig.parked.returns.counts)")
    }

    /// When the pool has no room for the page by its turn (its capacity changed, memory pressure), the page is closed
    /// and leaves the window: nothing holds it in the parking view with no owner.
    @Test func aPageThePoolHasNoRoomForAtItsTurnIsClosed() async throws {
        let rig = Rig()
        defer { rig.tearDown() }
        let page = try rig.closedPage()
        try #require(rig.close(page), "fixture: the page was not kept")
        rig.room = false

        rig.parked.settleReturned()
        #expect(rig.spares.isEmpty)
        #expect(page.model.pageClosed && page.superview == nil, "a page the pool refused stayed in the window, open")
        #expect(!rig.parked.returns.holds(page) && rig.parked.returns.counts.left == 1, "\(rig.parked.returns.counts)")
    }

    /// A page whose tab's release never comes leaves the window at its deadline from where it waits, hidden; one that
    /// its pane shows again by then stays; one whose release came has no deadline.
    @Test func aReleaseThatNeverComesEndsTheWaitWhereThePageIs() async throws {
        let rig = Rig()
        defer { rig.tearDown() }
        let lost = try rig.closedPage(), shownAgain = try rig.closedPage(), released = try rig.closedPage()
        for page in [lost, shownAgain, released] {
            #expect(rig.parked.returns.keep(page, in: rig.parking, of: rig.window, moving: false))
        }
        #expect(rig.parked.returns.released(released, in: rig.parking, of: rig.window))
        shownAgain.isHidden = false

        // Every deadline is over.
        rig.parked.returns.expire(after: .milliseconds(-1), in: rig.parking)
        #expect(lost.superview == nil && !rig.parked.returns.holds(lost), "a page whose release never came still waits in its pane")
        #expect(shownAgain.superview === rig.pane && !rig.parked.returns.holds(shownAgain), "a page its pane shows again was taken out of the pane")
        #expect(released.superview === rig.pane && rig.parked.returns.holds(released), "a page whose release came lost its turn at a deadline")
        #expect(rig.parked.returns.pending() == 1)
    }

    /// The pool's room counts the pages that wait for their turn: they are not in its queue yet, and without the count
    /// a run of closes before a rest would be taken back past the room.
    @Test func pagesThatWaitForTheirTurnHoldTheirRoom() {
        var slot = AgentPaneSpareSlot<String>(capacity: 1, returns: 2)
        slot.parked("made")
        #expect(slot.takesBack(with: 0) && slot.takesBack(with: 1))
        #expect(!slot.takesBack(with: 2), "a third closed page was taken back over the pool's own and two that wait")
        slot.returned("closed 1")
        #expect(slot.takesBack(with: 0) && !slot.takesBack(with: 1))
    }
}
