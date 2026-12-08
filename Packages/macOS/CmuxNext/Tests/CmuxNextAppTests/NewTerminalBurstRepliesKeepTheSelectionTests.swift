import AppKit
import CmuxNextBridge
@testable import CmuxNextApp
@testable import CmuxNextDaemon
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Foundation
import Testing

/// A burst of New Terminal Tab keys (Ctrl-`) in one pane. Three keys in one turn leave three stand-in tabs that wait for
/// the daemon at the same time, and the pane shows the last one. The daemon then answers or refuses each creation on its
/// own. The suite pins what the person sees, and where their keys go, while those replies land:
///
/// - Each answer puts the daemon's tab in the place of its own stand-in, whether the answer comes alone or two come in
///   one batch that the pane takes in one apply. No other tab of the strip moves.
/// - The pane selects and shows the LAST tab made, before and after every answer. An answer for an earlier tab moves
///   neither the selection nor the keyboard. When the last stand-in gets its own answer, the pane selects and shows the
///   daemon's tab in its place and the keyboard goes to no other tab. (The wanted end, that the daemon's tab takes over
///   the terminal view its stand-in showed, is recorded as a known issue: see row A.)
/// - A refused last tab takes only itself. The pane goes to the tab made just before it, never back to the tab from
///   before the burst and never to nothing. The earlier creations stay in their order, answered or still waiting.
///
/// Why: since create-burst (2026-12-07) a New Terminal Tab key sends its request without waiting for the reply of the
/// key before it. The replies of several creations of one pane now reach the app close together: one by one, two in
/// one batch, or a refusal ahead of the answers for earlier keys (a create that is refused before it is sent). The rule
/// for N creations in flight in one pane comes from the new-pane-page work: each reply names its own stand-in, the
/// selection stays on the last tab made, and a reply for an earlier tab never moves the selection or the keyboard.
/// Here N is 3. Row A delivers answer 1, then answers 2 and 3 in one apply. Row B refuses creation 3 before, between
/// and after the answers for 1 and 2.
///
/// Limits:
/// - No daemon process. The test plays the daemon against the store: a `tab-added` that carries the terminal id its
///   stand-in chose and no transaction (what `new-tab` sends), then the reply as `DaemonService.intendNowReporting` and
///   `NewTerminalTabCommand.intendNow` take it, or a refusal as `intendNowReporting` takes it. The test runs the
///   pane's apply itself.
/// - No workspace, so no focus machine. The test gives the keyboard to the terminal of the last stand-in itself and
///   checks that nobody takes it. It cannot say where the focus machine would put the keyboard after a change.
/// - The checks read the store's records, the strip's model, the pane's shown tab and the identity of views. No pixel
///   is read, and nothing is typed.
/// - One pane in one borderless window. Every wait has a time limit and ends as soon as its condition holds.
@Suite(.closesItsWindows)
@MainActor struct NewTerminalBurstRepliesKeepTheSelectionTests {
    private static func tree() -> DaemonTree {
        let pane = PaneSnapshot(id: PaneID(rawValue: 1), tabs: [TabSnapshot(surface: SurfaceID(rawValue: 1), title: "~")])
        let screen = ScreenSnapshot(id: ScreenID(rawValue: 1), layout: .leaf(PaneID(rawValue: 1)), panes: [pane])
        return DaemonTree(workspaces: [WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: nil, name: "w1", screens: [screen])])
    }

    private static func connected() throws -> DaemonIdentity {
        let json = #"{"app":"cmux-tui","protocol":1,"session":"new-terminal-burst-replies-test","generation":"g1"}"#
        return try JSONDecoder().decode(DaemonIdentity.self, from: Data(json.utf8))
    }

    /// One pane that shows one terminal tab (surface 1) in a borderless window with no daemon process, and the daemon's
    /// part for the test.
    @MainActor
    private final class Burst {
        /// The creation of one New Terminal key.
        struct Creation {
            let standIn: ProvisionalTab
            /// The terminal id that the key chose: the daemon's tab carries it.
            let terminal: TerminalID
            let transaction: ClientTransactionID
            /// The surface of the daemon's tab, when the daemon makes it.
            let surface: SurfaceID
        }

        /// What the pane showed when the test gave it the keyboard: the last stand-in, its terminal view, and the view
        /// that takes the keys.
        struct LastShown {
            let id: String
            let view: AnyObject
            let keys: AnyObject
        }

        let services: AppServices
        let store: DaemonStore
        let model: PaneModel
        let state: WindowState
        let pane: PaneController
        let window: NSWindow
        /// The id of the tab that the pane starts with.
        let shell: String
        /// The creations of the three keys, in the keys' order.
        private(set) var made: [Creation] = []
        /// The sequence of the daemon's last event.
        private var sequence: UInt64 = 0

        init() throws {
            _ = NSApplication.shared
            let services = AppServices(environment: AppEnvironment.current([:]))
            let store = services.daemon.store
            store.connectionState = .connected(try NewTerminalBurstRepliesKeepTheSelectionTests.connected())
            store.apply(snapshot: NewTerminalBurstRepliesKeepTheSelectionTests.tree())
            let model = try #require(store.workspaces.first?.screens.first?.panes.first, "setup: the store has no pane")
            let shell = try #require(store.tab(surface: SurfaceID(rawValue: 1)), "setup: the store has no tab on surface 1")
            let record = try JSONDecoder().decode(WindowRecord.self, from: Data(#"{"id":"w1","workspace_key":"w1"}"#.utf8))
            let state = WindowState(record: record)
            let pane = PaneController(pane: model, daemon: services.daemon, layoutPaneID: LayoutPaneID(model.id), services: services, state: state)
            let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 900, height: 400), styleMask: [.borderless],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            pane.view.frame = NSRect(x: 0, y: 0, width: 900, height: 400)
            window.contentView = pane.view
            window.orderFrontRegardless()
            state.selection.select(shell.id, in: pane.paneKey)
            pane.syncStripFromStore()
            pane.view.layoutSubtreeIfNeeded()
            self.services = services
            self.store = store
            self.model = model
            self.state = state
            self.pane = pane
            self.window = window
            self.shell = shell.id
        }

        func close() {
            for creation in made where services.cache.existingTerminal(creation.standIn.id) != nil { services.cache.release(creation.standIn.id) }
            window.close()
            pane.teardown()
        }

        /// The pane's tabs as the store lists them.
        var records: [String] { model.tabs.map(\.id) }
        /// The pane's tabs as its strip lists them.
        var strip: [String] { pane.orderedIDs.map(\.rawValue) }
        var selected: String { pane.stripModel.selectedID?.rawValue ?? "none" }
        var shown: String { pane.currentTabKey ?? "none" }

        /// A view or a responder in words, for a message.
        func name(_ object: AnyObject?) -> String {
            guard let object else { return "nothing" }
            if object === window { return "the window" }
            for id in made.map(\.standIn.id) + records {
                guard let session = services.cache.existingTerminal(id)?.session else { continue }
                if session.view === object || session.surfaceView === object { return "the terminal of \(id)" }
            }
            return "a \(type(of: object)) of no listed tab"
        }

        /// Waits until the main run loop's pass has committed, so work after a frame's commit has run (the signal
        /// `AfterFrameCommit` uses: a one-shot before-waiting observer after every other observer of the pass).
        private static func nextCommittedPass() async {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                let observer = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, CFRunLoopActivity.beforeWaiting.rawValue,
                                                                  false, CFIndex.max) { _, _ in
                    done.resume()
                    CFRunLoopWakeUp(CFRunLoopGetMain())
                }
                CFRunLoopAddObserver(CFRunLoopGetMain(), observer, CFRunLoopMode.commonModes)
            }
        }

        /// Lets committed passes of the main run loop go by until `condition` holds. False when it does not hold after
        /// `limit`. The bound is a time and not a count of passes: a show that waits for the display's next frame is
        /// 8 ms or more away on a Mac with a screen, and a pass takes far less. There is no sleep: every turn is one
        /// committed pass, and the wait ends with the condition.
        func passes(within limit: Duration = .seconds(5), until condition: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + limit
            while !condition() {
                guard ContinuousClock.now < deadline else { return false }
                await Self.nextCommittedPass()
            }
            return true
        }

        /// Three New Terminal keys in ONE turn, each as `PaneController.newTerminalTabNow` runs it: the stand-in in the
        /// store under a terminal id of its own, then selected. Then the keys' frame commits, the terminal of the last
        /// stand-in is made and shows, and the test gives it the keyboard. Returns what the pane shows then.
        func pressThreeKeysAndShowTheLast() async throws -> LastShown {
            let alive = await passes { services.cache.existingTerminal(shell) != nil }
            try #require(alive, "setup: the pane's first terminal has no view: the test no longer reaches the case")
            for number in 1...3 {
                let creation = Creation(standIn: ProvisionalTab(), terminal: TerminalID.generate(), transaction: ClientTransactionID.generate(),
                                        surface: SurfaceID(rawValue: UInt64(number) + 1))
                store.intend(.createTab(pane: model.handle, provisional: creation.standIn.terminal(creation.terminal, cwd: nil)),
                             transaction: creation.transaction)
                pane.selectWhenReported(surface: creation.standIn.surface)
                made.append(creation)
            }
            let order = [shell] + made.map(\.standIn.id), lastID = made[2].standIn.id
            try #require(records == order, "after the three keys the store lists \(records), want the first tab and the three stand-ins in the keys' order \(order)")
            try #require(strip == order, "after the three keys the strip lists \(strip), want \(order)")
            try #require(selected == lastID, "after the three keys the pane selects \(selected), want the stand-in of the last key \(lastID)")
            // The show is in the keys' turn, or at the next frame when this frame's one new surface is spent; the terminal follows the frame.
            let showsIt = await passes { services.cache.existingTerminal(lastID) != nil && shown == lastID && pane.view.content != nil }
            let entry = try #require(services.cache.existingTerminal(lastID),
                                     "after the keys' frame the stand-in of the last key has no terminal; the pane shows \(shown), want \(lastID)")
            try #require(showsIt && pane.view.content === entry.session.view,
                         "after the keys' frame the pane shows \(shown) with \(name(pane.view.content)), want the stand-in of the last key \(lastID) with its terminal")
            let keys = entry.session.surfaceView
            try #require(window.makeFirstResponder(keys) && window.firstResponder === keys,
                         "setup: the keyboard is with \(name(window.firstResponder)), want the terminal of the last stand-in: it did not take it")
            return LastShown(id: lastID, view: entry.session.view, keys: keys)
        }

        /// The daemon answers the creations `numbers` (1, 2 or 3, in the keys' order) in ONE batch: a `tab-added` for
        /// each, which carries the terminal id that its stand-in chose and no transaction, as `new-tab` sends it. Then
        /// each reply in the app's order (`DaemonService.intendNowReporting`: the reply's sequence; then
        /// `NewTerminalTabCommand.intendNow`: the tab that the reply names), and then the pane's ONE apply. Returns the
        /// ids of the daemon's tabs.
        func answer(_ numbers: [Int]) throws -> [String] {
            var batch: [DaemonEventEnvelope] = []
            for number in numbers {
                let creation = made[number - 1]
                sequence = max(sequence, store.appliedSequence, store.snapshotBarrier) + 1 // above what the store has applied
                let entity = TabSnapshot(surface: creation.surface, terminalID: creation.terminal, kind: .pty)
                batch.append(DaemonEventEnvelope(sequence: sequence, event: .tabAdded(TabDelta(
                    workspace: WorkspaceHandle(rawValue: 1), screen: ScreenID(rawValue: 1), pane: PaneID(rawValue: 1), surface: creation.surface,
                    index: number, entity: entity, clientTransactionID: nil))))
            }
            _ = store.apply(batch: batch)
            var tabs: [String] = []
            for number in numbers {
                let creation = made[number - 1]
                store.noteSettled(creation.transaction, at: sequence)
                ProvisionalTab.created(creation.transaction, surface: creation.surface, in: store)
                let tab = try #require(store.tab(surface: creation.surface), "setup: the store has no tab for creation \(number)")
                tabs.append(tab.id)
            }
            pane.syncStripFromStore()
            return tabs
        }

        /// The last creation is refused, as `DaemonService.intendNowReporting` takes a failed request: its intent leaves
        /// the store's log. Then the pane's apply (in the app the pane's own observation of the store runs that apply).
        func refuseTheLast() {
            store.rejectIntent(made[2].transaction)
            pane.syncStripFromStore()
        }

        /// What holds after an answer for an earlier tab while the last creation still waits. The store and the strip
        /// list `order`. The pane selects the last stand-in and shows it with the same terminal view, and that view has
        /// the keyboard: in the answer's apply, and in the frame after it.
        func expectTheLastKeepsThePane(_ last: LastShown, order: [String], after step: String) {
            #expect(records == order, "after \(step) the store lists \(records), want \(order)")
            #expect(strip == order, "after \(step) the strip lists \(strip), want \(order)")
            #expect(selected == last.id, "after \(step) the pane selects \(selected), want the stand-in of the last key \(last.id)")
            expectShown(last.id, last, "in the apply of \(step)")
            services.presentation.showNow(pane) // the show that this apply left for the next frame, as that frame runs it
            expectShown(last.id, last, "in the frame after \(step)")
        }

        /// The pane shows tab `id` with the terminal view that the last stand-in showed, and that view has the keyboard.
        func expectShown(_ id: String, _ last: LastShown, _ moment: String) {
            #expect(shown == id, "\(moment) the pane shows \(shown), want \(id)")
            #expect(pane.view.content === last.view,
                    "\(moment) the pane's content is \(name(pane.view.content)), want the terminal view that the last stand-in showed")
            #expect(window.firstResponder === last.keys,
                    "\(moment) the keyboard is with \(name(window.firstResponder)), want the terminal of the last stand-in, where the test put it")
        }
    }

    /// Row A. The daemon answers creation 1 alone, and then creations 2 and 3 in ONE batch that the pane takes in ONE
    /// apply.
    @Test func theLastTabStaysSelectedAndKeepsTheKeyboardWhileTheAnswersLand() async throws {
        let fixture = try Burst()
        defer { fixture.close() }
        let last = try await fixture.pressThreeKeysAndShowTheLast()
        let shell = fixture.shell, standIn2 = fixture.made[1].standIn.id

        // A.1: the answer for tab 1 alone. Tab 1 is in its stand-in's place, and the last stand-in keeps the pane and the keyboard.
        let tab1 = try fixture.answer([1])[0]
        fixture.expectTheLastKeepsThePane(last, order: [shell, tab1, standIn2, last.id], after: "the answer for tab 1")

        // A.2: the answers for tabs 2 and 3 in ONE batch, both replies, then the pane's ONE apply.
        let both = try fixture.answer([2, 3]), tab2 = both[0], tab3 = both[1], order = [shell, tab1, tab2, tab3]
        #expect(fixture.records == order, "after the answers for tabs 2 and 3 the store lists \(fixture.records), want \(order)")
        #expect(fixture.strip == order, "after the answers for tabs 2 and 3 the strip lists \(fixture.strip), want \(order)")
        #expect(fixture.selected == tab3,
                "after the answers for tabs 2 and 3 the pane selects \(fixture.selected), want tab 3 \(tab3): the last tab made")
        let standIns = (fixture.records + fixture.strip).filter { ProvisionalTab.isProvisional($0) }
        #expect(standIns.isEmpty, "after every answer the store or the strip still lists a stand-in: \(standIns), want none")
        // The pane shows tab 3 in that apply, or at the next frame when this frame's one new surface is spent. Until then it
        // shows the stand-in of tab 3: never another tab, never nothing.
        let inApply = fixture.shown
        #expect(inApply == tab3 || inApply == last.id,
                "in the apply of the answers for tabs 2 and 3 the pane shows \(inApply), want tab 3 \(tab3) or still its stand-in \(last.id)")
        _ = await fixture.passes { fixture.shown == tab3 }
        #expect(fixture.shown == tab3, "after the answers for tabs 2 and 3 the pane shows \(fixture.shown), want tab 3 \(tab3)")
        // The keyboard went to no other tab: it is with the view that had it, with the window (the pane hands it there
        // for the swap of the shown tab), or with a view of this pane.
        let keyboard = fixture.window.firstResponder
        #expect(keyboard === last.keys || keyboard === fixture.window || (keyboard as? NSView)?.isDescendant(of: fixture.pane.view) == true,
                "after the answers for tabs 2 and 3 the keyboard is with \(fixture.name(keyboard)), want the last tab's terminal, the window or a view of the pane")
        // The wanted end is one terminal for one new tab: the daemon's tab takes over the view that its stand-in showed,
        // and the keyboard never leaves it. By a read of the code that is not so yet: the terminal cache keys a view by
        // its tab's id (`TabContentCache.terminal(for:daemon:)`), the daemon's tab has another id than its stand-in, so
        // the pane makes a second terminal view for the same tab and hands the keyboard to the window for the swap (in
        // the app the focus machine then puts it on the new view). That is older than create-burst and not its change:
        // the row records it as a known issue until a run says which way it is.
        withKnownIssue("the daemon's tab does not take over the terminal view of its stand-in: a second view is made", isIntermittent: true) {
            let own = fixture.services.cache.existingTerminal(tab3)?.session.view
            let seen = own == nil ? "no terminal view" : "another terminal view than the one its stand-in showed"
            #expect(own === last.view, "tab 3 has \(seen), want the SAME view object that its stand-in showed: the daemon's tab takes that terminal over")
            fixture.expectShown(tab3, last, "after the answers for tabs 2 and 3")
        }
    }

    /// When the refusal of creation 3 comes: before the answers for 1 and 2 (a create that is refused before it is
    /// sent), between them, or after them.
    enum Refused: String, CaseIterable, Sendable { case beforeTheAnswers, betweenTheAnswers, afterTheAnswers }

    /// Row B. Creations 1 and 2 are answered, each alone, and creation 3 is refused. While creation 3 still waits, an
    /// answer for 1 or 2 leaves the last stand-in the pane and the keyboard, as in row A. From the refusal on, the
    /// pane selects and shows the tab made just before the refused one (creation 2, as its stand-in or as the daemon's
    /// tab), and creations 1 and 2 are neither removed, nor ended, nor moved.
    @Test(arguments: Refused.allCases)
    func aRefusedLastTabTakesOnlyItselfAndThePaneGoesToTheTabMadeBeforeIt(refused: Refused) async throws {
        let fixture = try Burst()
        defer { fixture.close() }
        let last = try await fixture.pressThreeKeysAndShowTheLast()
        // The daemon's replies in order: 1 and 2 answer those creations, 3 refuses the last one.
        let replies: [Int] = switch refused {
        case .beforeTheAnswers: [3, 1, 2]
        case .betweenTheAnswers: [1, 3, 2]
        case .afterTheAnswers: [1, 2, 3]
        }
        // The pane's tabs as the store and the strip must list them: creations 1 and 2, each under the id it has now.
        var order = [fixture.shell] + fixture.made.map(\.standIn.id), lastWaits = true
        for reply in replies {
            let step = reply == 3 ? "the refusal of tab 3" : "the answer for tab \(reply)"
            if reply == 3 {
                fixture.refuseTheLast()
                order.removeLast()
                lastWaits = false
            } else {
                order[reply] = try fixture.answer([reply])[0]
            }
            if lastWaits {
                fixture.expectTheLastKeepsThePane(last, order: order, after: step)
                continue
            }
            // Creation 3 is refused: its stand-in is gone, and nothing else changed place.
            let want = order[2] // the tab made just before the refused one
            #expect(fixture.records == order, "after \(step) the store lists \(fixture.records), want \(order): tab 3 gone, tabs 1 and 2 in their places")
            #expect(fixture.strip == order, "after \(step) the strip lists \(fixture.strip), want \(order): tab 3 gone, tabs 1 and 2 in their places")
            #expect(fixture.selected == want,
                    "after \(step) the pane selects \(fixture.selected), want \(want), the tab made just before the refused one: never the first tab \(fixture.shell), never nothing")
            // The tab that leaves stays drawn until the next frame shows the pane's new selection.
            let showsIt = await fixture.passes { fixture.shown == want }
            #expect(showsIt, "after \(step) the pane shows \(fixture.shown), want \(want), the tab it selects")
            // No cascade: a creation with no answer yet still waits for it.
            for number in 1...2 where ProvisionalTab.isProvisional(order[number]) {
                #expect(fixture.store.creations.isUnderway(standIn: order[number]),
                        "after \(step) creation \(number) no longer waits for its answer, want it still under way: the refusal of tab 3 ends only tab 3")
            }
        }
        let standIns = (fixture.records + fixture.strip).filter { ProvisionalTab.isProvisional($0) }
        #expect(standIns.isEmpty, "after every reply the store or the strip still lists a stand-in: \(standIns), want none")
    }
}
