import AppKit
@testable import CmuxNextAgentPane
import CmuxNextPages
import CmuxNextTestSupport
import CmuxNextWakeups
import CmuxNextWakeupsTestSupport
import Testing

/// What the spare pool's parked New Tab pages cost per action (`AgentPaneParkedSpares`), by count: layouts of a page
/// nobody sees (`PageOffscreenParking.Counts`) and pictures of it.
///
/// Before (scroll lane and the no-input control of 2026-12-08, three stall owners): a fit 120 ms after every pane
/// layout change, which fitted a prefetching page back and started the prefetch again; a frame and a cover per answer
/// of the chat list; three split renders per change of it. Each one a layout of the parked page and, in Chromium, a
/// show and a hide of its view and child window: 90 to 130 ms of main thread each in a loaded app, with no tab opened
/// by anyone. The rule now: an action's own turn lays no parked page out, an action that leaves the pane's size alone
/// (a tab open, a tab close) lays none out at all, pictures are taken only for a person who acts, and none of it
/// depends on how many actions came before.
@MainActor @Suite(.serialized, .closesItsWindows) struct AgentPaneParkedSparesTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    /// One parked New Tab page in a window's parking view, as the pool's warm leaves it, with the App's side played by
    /// the test: the pane's size, whether the app is busy, the person's input.
    @MainActor private final class Rig {
        /// A size no other test stores a New Tab frame at (a cover lands in the app's frames).
        static let full = CGSize(width: 947, height: 683)

        let turns = ParkedTurnsRig()
        let frames = AgentPaneNewTabFrame()
        let window: NSWindow
        let content: NSView
        let parking = PageOffscreenParking()
        let view: AgentPaneView
        var size = Rig.full
        var busy = false
        var inputs = 0
        var splits: AgentPaneParkedSpares.Splits?
        /// Pictures taken of the parked page (each one a show and a hide of a Chromium page).
        var pictures = 0
        /// Closed pages that came back over the pool's one page, parked beside it.
        var over: [AgentPaneView] = []
        let pictured = ParkedSignal()
        /// Each level of rest what the page draws reached.
        let rested = ParkedSignal()
        private var onInput: (@MainActor () -> Void)?
        private(set) lazy var parked = AgentPaneParkedSpares(parking: parking, frames: frames, on: turns.work, clock: turns.clock, host: .init(
            size: { [unowned self] in self.size }, busy: { [unowned self] in self.busy }, inputs: { [unowned self] in self.inputs },
            whenInput: { [unowned self] in self.onInput = $0 }, views: { [unowned self] in [self.view] + self.over }, splits: { [unowned self] _ in self.splits },
            surplus: { [unowned self] in self.over.popLast() }))

        init() throws {
            _ = NSApplication.shared
            let file = try #require(AgentPageTestRoot.page)
            view = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent)),
                                              source: .bundled(file), pageHost: false))
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 900), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            content = NSView(frame: NSRect(x: 0, y: 0, width: 1200, height: 900))
            window.contentView = content
            // The warm: the parking view at the pane's size, then the page it makes, painted, and its cover.
            parked.park(in: content, forPage: true)
            parking.addSubview(view)
            view.frame = parking.bounds
            let pool = parked.content.onRest
            parked.content.onRest = { [rested] level in
                pool?(level)
                rested.fire()
            }
            AgentPaneNewTabFrame.shared.pageMade(view.model)
            frames.pageMade(view.model)
            view.model.markPainted()
            view.redraw.snapshotOverride = { [weak self] in
                guard let self else { return nil }
                pictures += 1
                pictured.fire()
                return NSImage(size: view.frame.size)
            }
        }

        /// A closed New Tab page comes back while the pool holds its own: parked beside it, over the capacity.
        func comesBack() throws -> AgentPaneView {
            let file = try #require(AgentPageTestRoot.page)
            let page = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent)),
                                                  source: .bundled(file), pageHost: false))
            parking.addSubview(page)
            page.frame = parking.bounds
            page.model.markPainted()
            page.redraw.snapshotOverride = { NSImage(size: page.frame.size) }
            over.append(page)
            parked.surplus.returned()
            return page
        }

        func close() {
            over.forEach { $0.redraw.snapshotOverride = { nil }; $0.close() }
            parked.forget()
            view.redraw.snapshotOverride = { nil }
            view.close()
            window.close()
        }

        /// The warm's cover of the page it made.
        func warmCover() async throws {
            parked.snapshot(view)
            try await pictured.next("the warm's cover")
        }

        /// The person pressed a key.
        func input() {
            inputs += 1
            onInput?()
        }

        /// A tab opened or closed in the pane: its layout changed, its content size did not.
        func tabChange() { parked.layoutChanged(moving: false) }

        /// The chat list answered with other rows (a chat streams), and the page was told, as `AgentTabs` does.
        func listAnswered(_ design: String) {
            frames.chatsAnswered(.init(chats: [], nextCursor: nil, ready: true, enabled: true, design: design),
                                 query: .init(text: nil, cursor: nil, limit: 50), to: view.model)
            frames.capture(view, in: parking)
        }

        /// The app rests for the pool's quiet, and the turn that is then due runs, with those it queues.
        func rest() async throws {
            try await turns.advance(by: parked.quiet)
            try await turns.runQueued()
        }

        /// What the page draws rests long: no answer for `AgentPaneContentRest.long`, from a wait that began with the
        /// content as it is now.
        func contentRests() async throws {
            try await turns.advance(by: parked.content.settle)
            try await rested.next("the list's short rest")
            try await turns.advance(by: parked.content.long - parked.content.settle)
            try await rested.next("the list's long rest")
        }
    }

    /// The count the task asks for. After one earlier tab open and close or after fifty, one more costs the same:
    /// no layout of the parked page in its turn, none in the frames after it, none at rest, and one turn that looks.
    @Test(arguments: [1, 50]) func aTabOpenAndCloseLayNoParkedPageOutHoweverManyCameBefore(earlier: Int) async throws {
        let rig = try Rig()
        defer { rig.close() }
        for _ in 0..<earlier {
            rig.tabChange() // open
            rig.tabChange() // close
        }
        try await rig.rest()
        let before = rig.parking.counts, turns = rig.parked.work.counts.turns

        rig.tabChange()
        rig.tabChange()
        #expect(rig.parking.counts == before, "a tab open or close laid the parked page out in its own turn")
        await rig.turns.frames(8)
        #expect(rig.parking.counts == before && !rig.turns.asking, "the parked page was worked on in the frames after a tab open")
        try await rig.rest()
        #expect(rig.parking.counts == before, "a tab open and close cost a layout of the parked page: \(rig.parking.counts) after \(before)")
        #expect(rig.parked.work.counts.turns == turns + 1, "one turn at rest looks, whatever came before")
        #expect(rig.pictures == 0, "a tab open and close took a picture of the parked page")
    }

    /// A resize of the pane (a split, a divider drag of fifty frames): one layout of the parked page, at rest, at the
    /// final size.
    @Test(arguments: [1, 50]) func aResizeLaysTheParkedPageOutOnceAtRestAtTheFinalSize(frames: Int) async throws {
        let rig = try Rig()
        defer { rig.close() }
        let before = rig.parking.counts
        for step in 1...frames {
            rig.size.width = Rig.full.width - CGFloat(step) * 4
            rig.parked.layoutChanged(moving: true)
        }
        #expect(rig.parking.counts == before, "a frame of a resize laid the parked page out")
        try await rig.rest()
        #expect(rig.parking.counts.fits == before.fits + 1 && rig.parking.counts.pagesResized == before.pagesResized + 1,
                "\(frames) frames of a resize cost \(rig.parking.counts) after \(before)")
        #expect(rig.view.frame.size == rig.size && rig.parking.bounds.size == rig.size)
        #expect(rig.pictures == 0, "nobody acted: no picture at the new size")
    }

    /// While the app is busy (an open in flight, input that has not rested, a layout that moves) no parked page is
    /// laid out, however long.
    @Test func aBusyAppLaysNoParkedPageOut() async throws {
        let rig = try Rig()
        defer { rig.close() }
        let before = rig.parking.counts
        rig.size.height -= 100
        rig.busy = true
        rig.parked.layoutChanged(moving: false)
        for _ in 0..<4 {
            try await rig.turns.advance(by: rig.parked.quiet)
            await rig.turns.frames(4)
        }
        try await rig.turns.clock.waitForSleeper()
        #expect(rig.parking.counts == before && !rig.turns.asking, "a parked page was laid out while the app was busy")
        rig.busy = false
        try await rig.rest()
        #expect(rig.parking.counts.fits == before.fits + 1 && rig.view.frame.size == rig.size)
    }

    /// Chats stream and nobody touches the app: the list answers again and again, and the parked page is neither
    /// pictured nor laid out, and no timer runs for it. Then the person presses a key: one cover, at rest. Then the
    /// list goes on changing with no more input: no more pictures.
    @Test func aChatListThatChangesTakesNoPictureUntilThePersonActsAndThenOne() async throws {
        let rig = try Rig()
        defer { rig.close() }
        try await rig.warmCover()
        try await rig.contentRests()
        let before = rig.parking.counts, id = "\(ObjectIdentifier(rig))"

        for change in 1...10 { rig.listAnswered("\(id)-\(change)") }
        #expect(!rig.view.redraw.givesNewTabFrame, "an answer of the chat list started a frame capture of the parked page")
        await rig.turns.frames(8)
        #expect(rig.pictures == 1 && rig.parking.counts == before && !rig.turns.asking, "an unattended list change worked on the parked page")
        #expect(rig.turns.clock.sleeperCount == 0, "an unattended list change armed a timer")

        rig.input()
        #expect(rig.pictures == 1 && rig.parking.counts == before, "the picture was taken in the key's own turn")
        try await rig.turns.advance(by: rig.parked.quiet)
        try await rig.turns.runQueued() // the turn that looks: the list has not rested since the person acted
        try await rig.turns.advance(by: rig.parked.content.settle)
        try await rig.rested.next("the list's short rest")
        try await rig.turns.runQueued() // the list rested: the cover
        try await rig.pictured.next("the cover after the person acted")
        #expect(rig.pictures == 2 && rig.parking.counts == before, "one cover, no layout: \(rig.pictures) pictures, \(rig.parking.counts)")

        for change in 11...20 { rig.listAnswered("\(id)-\(change)") }
        // The wait for the long rest was under way: it finds the list changed and starts over.
        try await rig.turns.advance(by: rig.parked.content.long - rig.parked.content.settle)
        try await rig.contentRests()
        try await rig.turns.runQueued() // the long rest: the look for split frames (none to take here)
        #expect(rig.pictures == 2 && rig.parking.counts == before, "the list changed again with no input and the page was pictured again")
        for change in 21...30 { rig.listAnswered("\(id)-\(change)") }
        await rig.turns.frames(8)
        #expect(rig.pictures == 2 && rig.turns.clock.sleeperCount == 0 && !rig.turns.asking)
    }

    /// The split frames: started only after the person acted and the list rested long, in a turn at rest. A Cmd-T that
    /// takes a page while they render (or a closed page that comes back) ends them with no layout in its turn, where
    /// the prefetch's cancel fitted the page back; the one fit back comes at rest, after one such action or fifty.
    @Test(arguments: [1, 50]) func anActionDuringTheSplitRendersLaysNothingOutInItsTurn(actions: Int) async throws {
        let rig = try Rig()
        defer { rig.close() }
        let right = CGSize(width: 470, height: Rig.full.height)
        rig.splits = .init(full: Rig.full, sizes: [right], identity: [], renders: { cached in cached.contains(right) ? [] : [right, Rig.full] }, valid: { true })
        try await rig.warmCover()
        try await rig.contentRests()
        // The cover of the full size is held: the split frames have something to stand beside.
        let appearance = rig.view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])
        rig.frames.store(NSImage(size: Rig.full), size: Rig.full, appearance: appearance, generation: rig.frames.generation)
        await rig.turns.frames(8)
        #expect(!rig.parked.isPrefetching && rig.parked.report()["prefetch_starts"] == 0, "split frames were rendered for nobody")

        let before = rig.parking.counts
        rig.input()
        #expect(rig.parking.counts == before && !rig.parked.isPrefetching, "the split render started in the key's own turn")
        try await rig.turns.advance(by: rig.parked.quiet)
        while !rig.parked.isPrefetching { try await rig.turns.runQueued() }
        #expect(rig.parking.counts.fits == before.fits + 1 && rig.parking.bounds.size == right, "the first split render, in a turn at rest")

        let rendering = rig.parking.counts
        for _ in 0..<actions { rig.parked.acted() }
        #expect(!rig.parked.isPrefetching)
        #expect(rig.parking.counts == rendering, "an action during the split renders laid the parked page out in its own turn")
        await rig.turns.frames(8)
        #expect(rig.parking.counts == rendering, "… or in the frames after it")
        try await rig.rest()
        #expect(rig.parking.counts.fits == rendering.fits + 1 && rig.parking.bounds.size == Rig.full, "one fit back, at rest: \(rig.parking.counts)")
        #expect(rig.parked.report()["prefetch_restores"] == 1)
    }

    /// A closed page that came back over the pool's own (Cmd-T, then Cmd-W of the untouched page a second later) is
    /// not torn down in the close's turn, nor in the frames after it, nor while its keep lasts: it is there for the
    /// next Cmd-T. After its keep, a turn at rest closes it, and the pool's own page stays.
    @Test func aPageOverCapacityIsClosedAtRestAfterItsKeepAndNotBefore() async throws {
        let rig = try Rig()
        defer { rig.close() }
        rig.parked.surplus.keep = .seconds(30)
        let back = try rig.comesBack()
        #expect(back.superview === rig.parking, "the page was closed in the turn it came back in")
        await rig.turns.frames(8)
        rig.tabChange() // the close changed the pane's layout: a turn at rest follows it
        try await rig.rest()
        #expect(back.superview === rig.parking && rig.over.count == 1, "the page was closed in the rest after its close, before its keep ended")

        // Its keep ends with the app still at rest: the turn that closes it, and one that finds no other.
        try await rig.turns.advance(by: rig.parked.surplus.keep)
        try await rig.turns.runQueued()
        #expect(back.superview == nil && rig.over.isEmpty, "the page over capacity is still parked after its keep and a rest")
        #expect(rig.parked.surplus.retired == 1)
        #expect(rig.view.superview === rig.parking, "the pool's own page was closed with it")
    }
}
