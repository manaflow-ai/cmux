import AppKit
import CmuxNextCompat
@testable import CmuxNextPages
import CmuxNextWakeupsTestSupport
import Foundation
import Testing

/// The ask, 2026-12-08: "always keep a Settings tab warm so that cmd , is instant". Cmd-, claimed the pool's parked
/// spare at the key: the tab showed 16 refreshes before its page did (film, a session of 1,500 workspaces), after
/// the claim's round trip, the page's first reads and a frame at the pane's size. The page is now made, loaded and
/// drawn at rest (``KeptPage``), and the key only takes it. "Always": rest is quiet input alone, so terminals that
/// print all the time do not hold it.
@MainActor @Suite(.serialized) struct KeptPageTests {
    /// What the test moves by hand: the person's input, the app's activity (terminal output, frames), an open menu,
    /// the pane Cmd-, fills, and the pages made.
    private final class Hands {
        /// Whether the person's input has rested for the interval asked about.
        var inputQuiet = true
        var activity: UInt64 = 0
        /// Terminals print all the time: no two reads of the app's activity agree, so the pool's own deadline never passes.
        var printing = false
        var menuOpen = false
        var paneSize: CGSize? = CGSize(width: 640, height: 480)
        var makes = 0
        var cold: [PageWebView] = []
        /// The sizes the page was asked a frame at, and the answers the test still owes (`swift test` windows get
        /// no compositor frames).
        var frames: [CGSize] = []
        var owed: [@MainActor () -> Void] = []
    }

    /// A pool as the app makes it, the kept page on it with the app's way of making the page
    /// (`PageFactory.settingsPage(route:)`: a claim of the pool, else a page made cold), counted, and the kept page's
    /// rest on a clock the test moves.
    @MainActor private final class Rig {
        let hands: Hands
        let window: NSWindow
        let memory: ManualMemoryPressureSource
        let provider: RecordingPageProvider
        let pool: PageHostPool
        let clock: ManualClock
        let kept: KeptPage

        /// - Parameter webKitOnly: the person chose WebKit, so History and Cloud open from the spare too.
        init(webKitOnly: Bool = false) {
            let hands = Hands()
            let window = PageHostPoolLaunchWindowTests.shownWindow()
            let memory = ManualMemoryPressureSource()
            let provider = RecordingPageProvider()
            var policy = PageHostPool.Policy()
            policy.idleInput = .milliseconds(5)
            let pool = PageHostPool(memoryPressure: MemoryPressureEvents(source: memory), policy: policy,
                                    options: SettingsOpensFromParkedSpareTests.settingsOptions,
                                    activity: {
                                        if hands.printing { hands.activity += 1 }
                                        return hands.activity
                                    },
                                    isTrackingMenu: { hands.menuOpen },
                                    engineDecision: { page, options in
                                        PageEnginePolicy(preference: webKitOnly ? .webkit : .chromium, chromiumAvailable: true)
                                            .decide(for: page, options: options)
                                    })
            pool.follow(window)
            let clock = ManualClock()
            let kept = KeptPage(pool: pool, clock: clock, quiet: { _ in hands.inputQuiet }, size: { hands.paneSize }) { [weak pool, weak window] route in
                guard let pool else { return nil }
                hands.makes += 1
                let routes = [PageRoute(prefix: "cmux.settings.", provider: provider)]
                let options = SettingsOpensFromParkedSpareTests.settingsOptions
                if let claimed = pool.claim(.settings, routes: routes, route: route, options: options, window: window, focus: false) {
                    return claimed
                }
                let page = PageWebView(descriptor: .settings, routes: routes, route: route, options: options)
                if let page { hands.cold.append(page) }
                return page
            }
            pool.onSpareReady = { [weak kept] _ in kept?.spareReady() } // as the app wires it
            self.hands = hands
            self.window = window
            self.memory = memory
            self.provider = provider
            self.pool = pool
            self.clock = clock
            self.kept = kept
        }

        /// Waits (wall clock, bounded) for work a timer or a page started on the main actor.
        func until(_ done: () -> Bool) async {
            let start = ContinuousClock.now
            while !done(), ContinuousClock.now - start < .seconds(20) {
                await Task.yield()
                try? await Task.sleep(for: .milliseconds(2))
            }
        }

        /// The pool's spare is ready, as some time after launch in the app, with the person acting while it was
        /// built: its readiness then only asks for the kept page (``KeptPage/spareReady()``), which waits for rest.
        func spareIsReady() async throws {
            let quiet = hands.inputQuiet
            hands.inputQuiet = false
            pool.noteLikely()
            await until { pool.isSpareReady }
            hands.inputQuiet = quiet
            try #require(pool.isSpareReady, "no Settings spare is ready")
        }

        /// The frames `page` is asked for from here on are the test's to answer (``answerFrames(until:)``).
        func holdFrames(of page: PageWebView) {
            let hands = self.hands
            page.drawn.frameWait = { size, answer in
                hands.frames.append(size)
                hands.owed.append(answer)
            }
        }

        /// Answers the frames asked for, as they come, until `done` holds (bounded).
        func answerFrames(until done: () -> Bool) async {
            let hands = self.hands
            await until {
                let owed = hands.owed
                hands.owed = []
                owed.forEach { $0() }
                return done()
            }
        }

        /// The pool's idle interval passes on the kept page's clock: what waited for rest runs, or waits again.
        func intervalPasses() async throws {
            try await clock.waitForSleeper()
            clock.advance(by: pool.policy.idleInput)
        }

        /// The app is at rest for the interval, and the page the next open takes is there.
        func rested() async throws -> PageWebView {
            try await intervalPasses()
            await until { kept.page != nil }
            return try #require(kept.page, "no page was made at rest")
        }

        /// The reads of the settings' values the page made so far.
        var valueReads: Int { provider.ops.filter { $0 == "cmux.settings.list" }.count }

        /// Waits (bounded) until `done` holds after something the page asked of its provider.
        func recorded(_ stage: String, _ done: @escaping () -> Bool) async -> Bool {
            if done() { return true }
            let provider = self.provider
            let came = await PageTestWait.value(stage) { (finish: @escaping (Bool) -> Void) in
                provider.onRecord = { if done() { finish(true) } }
            }
            provider.onRecord = nil
            return came == true
        }

        /// Everything the page asked of its provider so far.
        private var asked: Int { provider.ops.count + provider.streams.count }

        /// Round trips through `page` until it asked nothing more across one: what it asks of its host before it
        /// answers a script has reached the provider by then.
        func settle(_ page: PageWebView) async {
            var seen = -1
            var rounds = 0
            while seen != asked, rounds < 20 {
                seen = asked
                rounds += 1
                for _ in 0..<2 {
                    _ = try? await page.callPageScript("return true;")
                    await Task.yield()
                }
            }
        }

        /// The page tab `key` opens and its pane takes the view, as the app's Settings service and its pane do in
        /// one turn.
        func open(_ key: String, route: String? = nil) -> PageWebView? {
            let page = kept.view(for: key, route: route)
            if let page, let content = window.contentView {
                page.frame = NSRect(origin: .zero, size: hands.paneSize ?? content.bounds.size)
                content.addSubview(page)
            }
            return page
        }

        /// The tab `key` closes: its view leaves the window, then its provider is told.
        func closeTab(_ key: String, showing page: PageWebView) {
            page.removeFromSuperview()
            kept.closed(key)
        }

        /// The page tab `key` opens as the app's does (`InternalPageView`): its view pins the page with constraints,
        /// out of a window, and its pane takes that view in the same turn.
        func openTab(_ key: String) throws -> (page: PageWebView, view: NSView) {
            let page = try #require(kept.view(for: key, route: nil))
            let content = try #require(window.contentView)
            let view = NSView(frame: NSRect(origin: .zero, size: hands.paneSize ?? content.bounds.size))
            page.translatesAutoresizingMaskIntoConstraints = false
            page.autoresizingMask = []
            view.addSubview(page)
            NSLayoutConstraint.activate([
                page.leadingAnchor.constraint(equalTo: view.leadingAnchor), page.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                page.topAnchor.constraint(equalTo: view.topAnchor), page.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            ])
            content.addSubview(view)
            view.layoutSubtreeIfNeeded()
            page.drawn.cameOnScreen(in: view)
            return (page, view)
        }

        /// That tab closes, in one turn: its view leaves the window, its page is detached, its provider is told.
        func closeTab(_ key: String, view: NSView) {
            view.removeFromSuperview()
            view.subviews.forEach { $0.removeFromSuperview() }
            kept.closed(key)
        }

        /// The page made ahead from the pool's ready spare, drawn where it waits at its pane's size; its frames are
        /// the test's to answer from here on.
        func drawnAhead() async throws -> PageWebView {
            let spare = try #require(pool.spare)
            holdFrames(of: spare)
            let page = try await rested()
            let pane = try #require(hands.paneSize)
            if !page.hasPainted { page.notePainted() } // the document's first paint, where the page waits
            await answerFrames { page.hasPainted && page.drawn.has(pane) }
            try #require(page.hasPainted && page.drawn.has(pane), "the page that waits holds no frame at its pane's size")
            return page
        }

        func close() {
            pool.onSpareReady = nil
            pool.isLikely = false // no spare is made after the test
            pool.dropSpare()
            pool.claimedHosts.forEach(pool.release)
            hands.cold.filter { !$0.isClosed }.forEach { $0.close() }
            window.close()
        }
    }

    /// The count of 2026-12-08: the key makes no page, claims none and reads nothing. It takes the one made at rest,
    /// which is the pool's spare, has its values and was told of a change made while it waited.
    @Test func theKeyMakesNoPageAndTakesTheOneMadeAtRest() async throws {
        let rig = Rig()
        defer { rig.close() }
        try await rig.spareIsReady()
        let spare = try #require(rig.pool.spare)
        #expect(rig.hands.makes == 0 && rig.kept.page == nil, "the spare's readiness made the page while the person was acting")

        let page = try await rig.rested()
        #expect(page === spare, "the page made at rest is not the pool's spare: a page was made cold, or a second host")
        #expect(rig.hands.makes == 1 && rig.kept.counts.madeAhead == 1 && rig.pool.claims.last?.spare == true)
        let read = await rig.recorded("the first reads of the page made ahead") { rig.provider.readAndListened }
        #expect(read, "the page made ahead did not read its values and listen for their changes: \(rig.provider.ops)")

        // Another writer changes a setting while the page waits.
        let reads = rig.valueReads
        rig.provider.announce(revision: 2)
        let reread = await rig.recorded("the read after a change") { rig.valueReads > reads }
        #expect(reread, "a page that waits for its key was not told of a change: it would show the old value at the key")
        await rig.settle(page)

        // The key. The person is acting from here on: the pool's next spare is not made into a page meanwhile.
        rig.hands.inputQuiet = false
        let before = (makes: rig.hands.makes, claims: rig.pool.claims.count, reads: rig.valueReads,
                      streams: rig.provider.streams.count)
        let shown = rig.open("tab")
        #expect(shown === page, "the key was not handed the page that waited")
        #expect(rig.hands.makes == before.makes && rig.pool.claims.count == before.claims, "the key made or claimed a page")
        #expect(rig.kept.counts.taken == 1 && rig.kept.counts.madeAtKey == 0 && rig.kept.counts.madeAhead == 1)
        #expect(rig.kept.page == nil, "the key's turn made the next page")
        await rig.settle(page)
        #expect(rig.valueReads == before.reads, "the page read its values at its key: \(rig.provider.ops)")
        #expect(rig.provider.streams.count == before.streams, "the page subscribed again at its key: \(rig.provider.streams)")
    }

    /// A page is made only at rest: not while the person acts in the idle interval, not under an open menu, and
    /// again at rest after the one that waited was taken.
    @Test func aPageIsMadeOnlyAtRest() async throws {
        let rig = Rig()
        defer { rig.close() }
        try await rig.spareIsReady()

        rig.hands.inputQuiet = false // a key, a click or a scroll inside the interval
        try await rig.intervalPasses()
        try await rig.clock.waitForSleeper() // the deadline ran, and waits for the next interval
        #expect(rig.hands.makes == 0 && rig.kept.page == nil, "a page was made while the person was acting")

        rig.hands.inputQuiet = true
        rig.hands.menuOpen = true
        try await rig.intervalPasses()
        try await rig.clock.waitForSleeper()
        #expect(rig.hands.makes == 0 && rig.kept.page == nil, "a page was made under an open menu")

        rig.hands.menuOpen = false
        let first = try await rig.rested()
        #expect(rig.hands.makes == 1 && rig.kept.counts.madeAhead == 1)

        // Taken: the next one is wanted, and made once the pool has its next spare and the person rests again.
        rig.hands.inputQuiet = false // the key
        #expect(rig.open("first") === first)
        #expect(rig.hands.makes == 1 && rig.kept.page == nil, "the next page was made in the key's turn")
        await rig.until { rig.pool.isSpareReady }
        try #require(rig.pool.isSpareReady, "the pool made no spare after the page that waited was shown")
        #expect(rig.hands.makes == 1 && rig.kept.page == nil, "the next spare's readiness made the page while the person was acting")
        rig.hands.inputQuiet = true
        let second = try await rig.rested()
        #expect(second !== first && rig.hands.makes == 2 && rig.kept.counts.madeAhead == 2)

        // A second tab, opened while the first shows its page, takes that one and makes nothing.
        #expect(rig.open("second") === second)
        #expect(rig.hands.makes == 2 && rig.kept.counts.taken == 2 && rig.kept.counts.madeAtKey == 0)
    }

    /// The page that waits is in the pool's window, out of sight, at the size of the pane its open fills, and
    /// follows that pane at rest; with no pane to size it for, it waits out of any window.
    @Test func thePageThatWaitsIsInTheWindowAtItsPanesSize() async throws {
        let rig = Rig()
        defer { rig.close() }
        rig.hands.paneSize = nil
        try await rig.spareIsReady()
        let page = try await rig.rested()
        #expect(page.window == nil && rig.kept.counts.parks == 0, "a page with no pane to draw for was put in a window")

        let pane = CGSize(width: 640, height: 480)
        rig.hands.paneSize = pane
        rig.kept.warm() // the pane's layout changed
        #expect(page.window == nil, "the want of the page laid it out in its own turn")
        try await rig.intervalPasses()
        await rig.until { page.window != nil }
        #expect(page.superview === rig.kept.parking && page.window === rig.window)
        #expect(page.bounds.size == pane && rig.kept.counts.parks == 1)
        #expect(rig.window.contentView?.bounds.intersects(rig.kept.parking.frame) == false, "the page waits over the window's content")

        let narrow = CGSize(width: 400, height: 480)
        rig.hands.paneSize = narrow
        rig.kept.warm()
        try await rig.intervalPasses()
        await rig.until { page.bounds.size == narrow }
        #expect(page.bounds.size == narrow && rig.kept.counts.parks == 2)

        rig.kept.settle() // at rest again with nothing changed: nothing is laid out, nothing made
        #expect(rig.kept.counts.parks == 2 && rig.hands.makes == 1)
    }

    /// Where it waits the page draws at its pane's size, so the open at that size waits for no frame; asked for a
    /// section at the key, its paint is taken back until it drew that section.
    @Test func takenAtTheSizeItDrewAtThePageKeepsItsPaintAndARouteTakesItBack() async throws {
        let rig = Rig()
        defer { rig.close() }
        try await rig.spareIsReady()
        let spare = try #require(rig.pool.spare)
        rig.holdFrames(of: spare) // `swift test` windows get no compositor frames: the test answers them
        let page = try await rig.rested()
        let pane = try #require(rig.hands.paneSize)
        let content = try #require(rig.window.contentView)
        if !page.hasPainted { page.notePainted() } // the document's first paint, where the page waits
        await rig.answerFrames { page.hasPainted && page.drawn.has(pane) }
        try #require(page.hasPainted && page.drawn.has(pane), "the page that waits holds no frame at its pane's size")

        let frames = rig.hands.frames.count
        rig.hands.inputQuiet = false // the key: the pool's next spare is not made into a page meanwhile
        #expect(rig.open("tab") === page)
        page.drawn.cameOnScreen(in: content)
        #expect(page.hasPainted && rig.hands.frames.count == frames, "taken at the size it drew at, the page was made to wait for a frame")

        // Its tab closes, it waits again, and the next open asks for a section.
        rig.closeTab("tab", showing: page)
        rig.hands.inputQuiet = true
        try await rig.intervalPasses()
        await rig.answerFrames { page.superview === rig.kept.parking && page.hasPainted }
        try #require(page.superview === rig.kept.parking && page.hasPainted, "the kept page does not wait drawn in the window")
        page.drawn.frameWait = { _, _ in }
        #expect(rig.kept.view(for: "again", route: "#/settings/appearance") === page)
        #expect(!page.hasPainted, "a page asked for another section where it waits still counted as painted on the old one")
    }

    /// A page a tab showed is kept when its tab closes: it is the next open's page, and nothing is made for it.
    /// One page is kept per app.
    @Test func aClosedTabsPageIsTheNextOpensPage() async throws {
        let rig = Rig()
        defer { rig.close() }
        try await rig.spareIsReady()
        let first = try await rig.rested()
        #expect(rig.open("first") === first)
        await rig.until { rig.kept.page != nil } // the pool's next spare, made into the next page when it is ready
        let second = try #require(rig.kept.page, "no page was made at the next spare's readiness")
        #expect(rig.open("second") === second)

        rig.closeTab("second", showing: second)
        #expect(rig.kept.page === second && !second.isClosed, "a closed tab's page was not kept for the next open")
        rig.closeTab("first", showing: first)
        #expect(rig.kept.page === first && second.isClosed, "two pages are kept after both tabs closed")

        let makes = rig.hands.makes
        #expect(rig.open("third") === first && !first.isClosed)
        #expect(rig.hands.makes == makes && rig.kept.counts.madeAtKey == 0, "a reopen made a page")
    }

    /// The film of 2026-12-08: Cmd-W on Settings, then Cmd-,: the tab stood six refreshes over the terminal's
    /// picture. The closed tab's page was put where it waits only at the next rest, and there the layout pass gave
    /// it no size (a page tab pins its page with constraints, and none was left), so the frame its return owed was
    /// paid at the key. It now goes there in the close's turn, laid out by its frame: its paint stands and no frame
    /// is owed, for a key in the next turn and for the ones after it, with no rest between.
    @Test func aClosedTabsPageWaitsInTheWindowFromItsClosesTurnAndTheNextKeysOweNoFrame() async throws {
        let rig = Rig()
        defer { rig.close() }
        try await rig.spareIsReady()
        let page = try await rig.drawnAhead()
        let pane = try #require(rig.hands.paneSize)
        let frames = rig.hands.frames.count

        rig.hands.inputQuiet = false // the keys from here on: nothing rests between them
        var shown = "first"
        var tab = try rig.openTab(shown)
        #expect(tab.page === page && page.hasPainted && rig.hands.frames.count == frames, "the first open waited for a frame")
        for key in ["second", "third"] { // Cmd-W, then Cmd-, in the next turn; and once more
            rig.closeTab(shown, view: tab.view)
            #expect(page.superview === rig.kept.parking && page.window === rig.window, "the closed tab's page left the window")
            rig.window.contentView?.layoutSubtreeIfNeeded() // the window's next layout pass
            #expect(page.frame.size == pane, "the page that waits lost its size to the layout pass: it draws nothing there")
            #expect(page.hasPainted && rig.hands.frames.count == frames, "the closed tab's page owes a frame where it waits")
            tab = try rig.openTab(key)
            shown = key
            #expect(tab.page === page && page.frame.size == pane, "the reopen did not take the closed tab's page")
            #expect(page.hasPainted && rig.hands.frames.count == frames, "the reopen right after the close waited for a frame")
        }
        #expect(rig.hands.makes == 1 && rig.kept.counts.taken == 3 && rig.kept.counts.madeAtKey == 0, "a reopen made a page")
    }

    /// An open never takes the kept page while its paint is owed and the other one's stands: where both wait, the
    /// pane's size changed, the kept one was asked for a frame at it, and the key came before that frame.
    @Test func anOpenTakesThePageWhosePaintStands() async throws {
        let rig = Rig()
        defer { rig.close() }
        try await rig.spareIsReady()
        let first = try await rig.drawnAhead()
        let tab = try rig.openTab("first")
        await rig.until { rig.kept.page != nil } // the pool's next spare, made into the next page at its readiness
        let second = try #require(rig.kept.page, "no page was made at the next spare's readiness")
        if !second.hasPainted { second.notePainted() }
        rig.closeTab("first", view: tab.view)
        try #require(rig.kept.page === first && first.hasPainted && second.hasPainted)

        rig.hands.paneSize = CGSize(width: 400, height: 480) // the pane the open fills is narrower now
        rig.kept.settle() // at rest: the kept page is asked for a frame at that size, which the test does not answer
        try #require(!first.hasPainted && second.hasPainted, "the kept page's paint stands at a size it never drew at")
        #expect(rig.open("second") === second, "the open took the page whose paint is owed while the other one's stood")
        #expect(rig.kept.page === first && !first.isClosed, "the kept page was dropped for the open that passed it by")
    }

    /// With no spare ready, and a pool that expects no page, nothing is made ahead (no page loads cold for a key
    /// that may never come), and the open makes its page at the key, as before.
    @Test func withNoSpareReadyNothingIsMadeAhead() async throws {
        let rig = Rig()
        defer { rig.close() }
        rig.kept.settle() // at rest, with no spare
        #expect(rig.hands.makes == 0 && rig.kept.page == nil, "a page was made cold ahead of its key")
        #expect(!rig.pool.holdsAhead && rig.pool.hostCount == 0)

        let opened = try #require(rig.open("tab"))
        #expect(rig.hands.makes == 1 && rig.kept.counts.madeAtKey == 1 && rig.kept.counts.taken == 0)
        rig.closeTab("tab", showing: opened)
        #expect(rig.kept.page === opened, "the page made at its key is not the one kept")
    }

    /// "Always" (2026-12-08): a session whose terminals print without a pause never rests by the pool's own rule,
    /// which counts terminal output and frames, so the pool made no spare and Settings was made at the key every
    /// time. The kept page's rest is quiet input alone: at it the spare is built, and it is claimed when it is ready,
    /// while the terminals print. It costs one page made while they do. A key or a click inside the interval still
    /// holds it.
    @Test func terminalsThatPrintAllTheTimeDoNotHoldThePageAndInputDoes() async throws {
        let rig = Rig()
        defer { rig.close() }
        rig.hands.printing = true
        rig.pool.noteLikely() // the app expects a page; the pool's own deadline is armed and never passes
        rig.kept.warm() // the launch's want

        rig.hands.inputQuiet = false
        try await rig.intervalPasses()
        try await rig.clock.waitForSleeper() // the deadline ran, and waits for the next interval
        #expect(rig.hands.makes == 0 && !rig.pool.isBuilding && rig.pool.spare == nil,
                "a page was made, or its spare built, while the person was acting")

        rig.hands.inputQuiet = true
        try await rig.intervalPasses() // at rest by quiet input: no spare is ready, so it is built now
        await rig.until { rig.kept.page != nil } // and claimed when it is ready: input stayed quiet through the build
        let page = try #require(rig.kept.page, "no page was made while the terminals print: the pool's own rule held it")
        #expect(rig.clock.sleeperCount == 0, "the page made at the spare's readiness left a deadline armed")
        #expect(rig.pool.claims.last?.page == PageDescriptor.settings.id && rig.pool.claims.last?.spare == true,
                "no Settings claim is listed while the terminals print: \(rig.pool.claims)")
        #expect(rig.hands.makes == 1 && rig.kept.counts.madeAhead == 1 && rig.pool.holdsAhead)
        #expect(rig.open("tab") === page && rig.kept.counts.madeAtKey == 0, "the key made its page in a session that prints")
    }

    /// The time after a launch in which Cmd-, still makes its page: the spare's readiness is the rest when the
    /// person's input stayed quiet through its build, so the page is made there and not one idle interval later.
    /// With a key or a click during the build it waits for the next rest, as before.
    @Test func theSparesReadinessMakesThePageWhenInputStayedQuietAndWaitsWhenItDidNot() async throws {
        let quiet = Rig()
        defer { quiet.close() }
        quiet.pool.noteLikely() // the pool builds its spare at its own rest; nobody acts meanwhile
        await quiet.until { quiet.kept.page != nil }
        let page = try #require(quiet.kept.page, "the spare's readiness made no page though input stayed quiet")
        #expect(quiet.hands.makes == 1 && quiet.kept.counts.madeAhead == 1 && quiet.pool.holdsAhead)
        #expect(quiet.clock.sleeperCount == 0, "the page waited for an idle interval after the spare's readiness")
        #expect(quiet.open("tab") === page && quiet.kept.counts.madeAtKey == 0)

        let acting = Rig()
        defer { acting.close() }
        try await acting.spareIsReady() // a key or a click while the spare was built
        #expect(acting.hands.makes == 0 && acting.kept.page == nil, "the spare's readiness made the page while the person was acting")
        let later = try await acting.rested() // the next rest
        #expect(acting.hands.makes == 1 && later === acting.pool.claimedHosts.first)
    }

    /// What a page made ahead costs: it is the pool's one host (the spare it was), and no other is built until it
    /// is first shown.
    @Test func aPageMadeAheadIsThePoolsOneHost() async throws {
        let rig = Rig()
        defer { rig.close() }
        try await rig.spareIsReady()
        let page = try await rig.rested()

        #expect(rig.pool.holdsAhead)
        #expect(rig.pool.hostCount == 1, "the page made ahead is a host more than the spare it was")
        #expect(!rig.pool.isSpareReady && !rig.pool.isBuilding && !rig.pool.shouldBuild)
        rig.pool.noteLikely()
        #expect(!rig.pool.timer.isScheduled, "a want of a spare builds a second host while a page waits for its key")

        #expect(rig.open("tab") === page)
        #expect(!rig.pool.holdsAhead)
        #expect(rig.pool.timer.isScheduled, "the pool makes no spare after the page made ahead was shown")
    }

    /// What drops the spare (memory pressure here; the last window closed, a projection and an engine change go the
    /// same way, ``PageHostPool/dropSpare()``) drops a page nobody was shown, and the open after it makes its page at
    /// the key. A page that was shown stays.
    @Test func memoryPressureDropsAPageNobodyWasShownAndKeepsOneThatWas() async throws {
        let rig = Rig()
        defer { rig.close() }
        try await rig.spareIsReady()
        let page = try await rig.rested()

        rig.memory.send(.warning)
        #expect(rig.kept.page == nil && page.isClosed, "the page made ahead outlived the warning that drops the spare")
        #expect(page.superview == nil && !rig.pool.holdsAhead && rig.pool.hostCount == 0)

        let opened = try #require(rig.open("tab"))
        #expect(opened !== page && rig.hands.makes == 2 && rig.kept.counts.madeAtKey == 1)
        rig.memory.send(.warning)
        #expect(!opened.isClosed, "a warning closed the Settings page the person has open")
        rig.closeTab("tab", showing: opened)
        rig.memory.send(.warning)
        #expect(rig.kept.page === opened && !opened.isClosed, "a warning closed the page kept for the reopen")
    }

    /// History and Cloud open from the same spare when they show in WebKit. One of them opened while the pool's host
    /// waits for Settings finds it as the spare it was; Settings then makes its page at its key, as before.
    @Test func anotherPagesOpenTakesTheHostMadeAheadAsItsSpare() async throws {
        let rig = Rig(webKitOnly: true)
        defer { rig.close() }
        try await rig.spareIsReady()
        let page = try await rig.rested()

        let history = rig.pool.claim(.history, routes: [], options: .standard, window: rig.window, focus: false)
        #expect(history === page, "History found no spare while the pool's one host waited for Settings")
        #expect(rig.kept.page == nil && !rig.pool.holdsAhead, "Settings would show the host History was given")
        #expect(page.superview == nil, "History's page was left where Settings waited")
        #expect(rig.pool.claims.last?.page == PageDescriptor.history.id && rig.pool.claims.last?.spare == true)
        #expect(rig.pool.hostCount == 1)
    }
}
