import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextTestSupport
import Foundation
import Testing

/// SHORTCUT FRAMES F2 (Lawrence 2026-11-02: "open the new tab instantly, the frame of ... pixel perfect"). A 120 Hz
/// video of Cmd-T (feat 1cb7548, cmux22) showed the spare's own screen in the first frame ("Choose folder"), then the
/// adopted page remounted with the tab's folder, then the folder's trust card came: the content moved twice after the
/// key. The parked spare must already draw the New Tab context a Cmd-T in its window gives (the focused pane's folder),
/// so the adoption changes no screen and the first frame is the final one.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"),
                  .closesItsWindows)
struct NewTabSpareContextTests {
    /// What a New Tab context draws: all of it but the key's input token, the bar's places (the page takes
    /// those in place, webviews newtab/adoption.ts `sameNewTabScreen`) and the warm chat list (read at load only).
    static func screen(_ page: AgentPaneNewTab?) -> AgentPaneNewTab? {
        guard var page else { return nil }
        (page.inputToken, page.warm) = (nil, nil)
        page.omnibar = AgentPaneOmnibar()
        return page
    }

    /// What a New Tab key in the row's terminal pane began, in counts and with no time: the frames that page views
    /// owe for a screen that they took (`AgentPaneView.oweNewTabFrame`), the pane's paint holds, and the journal's
    /// lines of the open (`AgentPaneSpareOpening.journalLine`).
    struct Began {
        var owedFrames: UInt64
        var holds: Int
        var opens: [String]
    }

    /// The journal's lines after `mark` that start with `prefix`, of every tab name.
    static func journal(after mark: UInt64, _ prefix: String) -> [String] {
        InputJournal.shared.entries().filter { $0.seq > mark }.compactMap { entry -> String? in
            if case .content(tab: _, event: let event) = entry.kind, event.hasPrefix(prefix) { return event }
            return nil
        }
    }

    /// `used`: the row is for the pool's path. The app starts on a New Tab page that the person did not touch, and
    /// the tab of a New Tab key takes that page's view before the pool's spare (`AgentTabStore.idlePage`). So the row
    /// counts each New Tab page of the app as used before its key (`NewTabOpenFramesTests.useEachNewTabPage`).
    ///
    /// The 2 other forms (`NewTabHoldMovesItsPageTests.theIdlePage`): the app's first New Tab page stays untouched,
    /// and the window then shows the row's workspace, so no window shows that page: an idle page view, with the
    /// context of another folder than the one that the key gives in the row's terminal pane.
    ///
    /// - `idle beside a page that stands`: the pool's page drew the key's context and owes no frame of it
    ///   (`AgentPaneView.standsAs`). Want: the key's tab takes the pool's page in the key's call, the record of the
    ///   open and the journal's line say `spare`, the idle page stays with its tab as it was, no page view owes a
    ///   frame from the key (0), and the pane begins no paint hold (0).
    /// - `idle beside no page that stands`: the pool's page has no handshake and no first paint, so the pool gave it
    ///   no context. Want, as before: the key's tab takes a page view that was there before the key and is not the
    ///   pool's, that page view then has the context that the key gives, the record says `idle`, and the pool keeps
    ///   its page with the screen that it drew.
    ///
    /// Limits. The pool's page is an inert WebKit page that the row marks as painted, and the row reads which page
    /// view the tab has and what the app's journal says: no pixel, and no frame of a Chromium page.
    @Test(arguments: ["used", "idle beside a page that stands", "idle beside no page that stands"])
    func theParkedSpareDrawsTheFocusedPanesContextBeforeCmdT(form: String) async throws {
        let used = form == "used", stands = form == "idle beside a page that stands"
        try await PasswordManagerRouteTests.withApp { services, _ in
            services.agentTabs.localHost = AgentSessionRef.host(installID: "cn-spare-context")
            try #require(services.agentTabs.canHostChat, "this build has no New Tab page")
            try await PasswordManagerRouteTests.until({ !services.windows.registry.isLaunching }, within: .seconds(60))
            let controller = try #require(services.windows.active)
            let window = try #require(controller.window)
            window.orderFrontRegardless()
            // The 2 idle forms: the app's first New Tab page and its tab, read while its window still shows it.
            // They ask the window for its made-ahead workspace first, while a pane still shows the first page, and no
            // other is made until the row ends (`NewTabIdlePageBySelectionTests.afterOneKey` does the same). The window
            // makes that workspace as idle work at a time that a row does not fix, with a page view for its New Tab tab.
            // In two runs without this the first page had left its tab at the key in one form and not in the other.
            var first: AgentPaneView?, firstTab: String?
            let store = services.daemon.store, pausedBefore = store.reservationPaused
            defer { store.reservationPaused = pausedBefore }
            if !used {
                try await NewTabHoldMovesItsPageTests.makesItsWorkspaceAhead(controller, services, row: "cn-spare-context, \(form)")
                store.reservationPaused = true
                let start = try await NewTabOpenFramesTests.focusedPane(services).1
                first = try await NewTabHoldMovesItsPageTests.theIdlePage(of: start, services)
                firstTab = start.currentTabKey
            }
            let folder = FileManager.default.temporaryDirectory.appending(path: "sf-spare-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let html = folder.appending(path: "index.html")
            try Data("<html><body>New Tab spare fixture</body></html>".utf8).write(to: html)
            let pool = services.newTabSpares
            var made: [AgentPaneView] = []
            var loaded: [AgentPaneNewTab] = []
            defer {
                pool.makeSpare = nil
                pool.dropAll()
                made.forEach { $0.close() }
                try? FileManager.default.removeItem(at: folder)
            }
            let workspace = try await services.windows.createWorkspace(WorkspaceSpawn(cwd: folder.path, name: "sf-spare", command: "/bin/sh"),
                                                                       into: controller.state.id)
            services.windows.show(workspaceID: workspace, in: controller.state)
            @MainActor func focused() -> PaneController? { controller.content?.focusedPane }
            // The page's folder (NewTabPageMachine: the selected terminal's, else the workspace's first tab's) is set
            // once the daemon's tab names it: the selected tab's own cwd can come later (fleet run 0b87f88f0040).
            @MainActor func keyCwd() -> String? {
                focused().flatMap { NewTabPage.page(services, selected: $0.selectedTab, window: window, pane: $0, paletteActions: false).cwd }
            }
            // The workspace's terminal pane gets the focus: a docked agent chat column can hold it (fleet run d87741821d15:
            // the focused pane showed a conversation, so the page had no folder). The workspace runs a shell, so it has a
            // terminal even where a new workspace opens on the New Tab page (display worker, step 151622cdd9f4).
            @MainActor func terminalPane() -> PaneController? {
                controller.content?.panes.values.first { pane in pane.selectedTab?.kind == .pty }
            }
            try await PasswordManagerRouteTests.until({
                guard controller.state.workspaceID == workspace, let pane = terminalPane() else { return false }
                if focused() !== pane { controller.focus.send(.focusPane(pane.paneKey, source: .intent)) }
                return focused() === pane && keyCwd() != nil
            }, report: {
                "shows \(controller.state.workspaceID ?? "nil"), selected \(focused()?.selectedTab.map { String(describing: $0.kind) } ?? "nil"), "
                    + "tab cwd \(focused()?.selectedTab?.cwd ?? "nil"), page cwd \(keyCwd() ?? "nil")"
            })
            let pane = try #require(focused())

            // An inert page stands in for WebKit's: the pool's own parking, fitting and context work run.
            pool.dropAll()
            pool.makeSpare = { page in
                loaded.append(page)
                let model = AgentPaneModel(host: services.agentTabs.host, newTab: page)
                guard let view = AgentPaneView(model: model, source: .bundled(html)) else { return nil }
                made.append(view)
                return view
            }
            pool.retarget(window)
            pool.prewarm()
            pool.start()
            try await PasswordManagerRouteTests.until({ pool.spare != nil }, report: { "no spare was parked" })
            let spare = try #require(pool.spare?.view)
            // The pool prepares only a page that finished its handshake and first paint (an adopt event before
            // React listens is lost). The inert page has neither: the pool must leave it alone until then.
            try await PasswordManagerRouteTests.until({ pool.deferredPrepares > 0 }, report: { "the pool never looked at the parked spare" })
            #expect(spare.model.newTab?.cwd == nil, "the pool prepared a page that had no handshake and no first paint")
            // The context Cmd-T gives the page (NewTabPage.open): the focused pane's.
            let keyPage = NewTabPage.page(services, selected: pane.selectedTab, window: window, pane: pane, paletteActions: false)
            try #require(keyPage.cwd != nil, "the focused terminal has no folder for the page")
            // The third form leaves the pool's page as it is: no handshake, no first paint, no context from the pool.
            if used || stands {
                spare.model.hasHandshake = true
                spare.model.markPainted()
                // It loads folderless: a spare's handshake keeps its load folder (the chat's start-folder roots), and
                // that folder must be no tab's; the tab's context comes after the load.
                #expect(loaded.allSatisfy { $0.cwd == nil }, "the spare loaded with folder \(loaded.compactMap(\.cwd))")
                try await PasswordManagerRouteTests.until({ Self.screen(spare.model.newTab) == Self.screen(keyPage) && spare.model.newTabPrepared },
                                                          within: .seconds(3),
                                                          report: {
                    "the parked spare draws cwd \(spare.model.newTab?.cwd ?? "nil"), home \(spare.model.newTab?.home ?? "nil"); "
                        + "Cmd-T gives cwd \(keyPage.cwd ?? "nil"), home \(keyPage.home ?? "nil")"
                })
            }
            // The second form: the pool's page paid the frame that it owed for the context from the pool (by a frame
            // of the page or, for a page that draws none where it waits, at the debt's own limit).
            if stands {
                try await PasswordManagerRouteTests.until({ !spare.owesNewTabFrame }, within: .seconds(10),
                                                          report: { "setup: the pool's page still owes the frame of the context that the pool gave it" })
            }

            // Cmd-T adopts it, and the screen it drew is the screen the tab gets: no remount after the key.
            let drawn = Self.screen(spare.model.newTab)
            if let first {
                let tabs = services.agentTabs, before = tabs.views.values.map { $0 }, openings = pool.openings.count, left = pane.currentTabKey
                let idleOfAnotherScreen = first.isUntouchedNewTab && Self.screen(first.model.newTab) != Self.screen(keyPage)
                try #require(idleOfAnotherScreen, "setup: the app's first New Tab page is not untouched before the key, or it has the context of the key already")
                // The key's own rule finds that page as the idle one (`AgentTabStore.idlePage`): once the window's switch to the
                // row's workspace settled, no pane draws its tab. A key that finds no idle page takes the pool's page by the
                // rule that was there before, so without this wait neither idle form says anything of the pick.
                try await PasswordManagerRouteTests.until({ tabs.idlePage(leaving: pane) === first }, within: .seconds(10),
                                                          report: { "setup: the key's rule does not find the app's first New Tab page as the idle page" })
                // A page of the pool stands as the key's screen (the app's `AgentPaneView.standsAs`, written out here so the row
                // also runs on a tree without it): it painted, it draws that screen, and it owes no frame of it. The form's
                // page is the only one of the pool that may.
                let standing = pool.spares.filter { $0.model.hasPainted && !$0.owesNewTabFrame && Self.screen($0.model.newTab) == Self.screen(keyPage) }
                let poolStands = standing.contains { $0 === spare }, othersStand = standing.count - (poolStands ? 1 : 0), inThePool = pool.spares.count
                try #require(poolStands == stands && othersStand == 0,
                             "setup: the pool's page stands as the key's screen: \(poolStands), and \(othersStand) other of its \(inThePool) pages do; the form wants \(stands) and 0")
                // The counts are read from the app's journal; the row leaves the journal as it found it.
                let journalWasOn = InputJournal.shared.isEnabled
                if !journalWasOn { InputJournal.shared.configure(InputJournalPolicy(enabled: true, recordsCharacters: false)) }
                defer { if !journalWasOn { InputJournal.shared.configure(InputJournalPolicy(enabled: false, recordsCharacters: false)) } }
                let pages = before + [spare], firstPainted = first.model.hasPainted
                let debts = { pages.reduce(UInt64(0)) { $0 &+ $1.model.newTabOwedFrame.serial } }
                let debtsBefore = debts(), mark = InputJournal.shared.entries(last: 1).last?.seq ?? 0
                NewTabPage.open(in: pane, seed: nil)
                let inTheTurn = NewTabHoldMovesItsPageTests.afterAKey(in: pane, left: left, services, openings: openings)
                let holdsAtTheReturn = pane.view.paintHold.kept != nil
                await NewTabPageAtItsFrameTests.frame(services)
                let took = pane.currentTabKey.flatMap { $0 == left ? nil : tabs.existingView($0) }
                let wasThere = before.contains { $0 === took }
                let began = Began(owedFrames: debts() &- debtsBefore, holds: Self.journal(after: mark, "paint-hold begin").count,
                                  opens: Self.journal(after: mark, "new-tab open "))
                let firstStays = firstTab.map { tabs.existingView($0) === first } ?? false
                print("""
                    NewTabSpareContextTests: the form `\(form)`, a New Tab key in a terminal pane while no window shows the app's \
                    first New Tab page: the new tab has a page view at the return of the key's call: \(inTheTurn.took != nil), \
                    after one frame: \(took != nil); it is the first page's view: \(took === first), a view that was there before \
                    the key: \(wasThere), the pool's page: \(took === spare); the open's record says `spare`: \
                    \(inTheTurn.record.map { String($0.spare) } ?? "no record"), `idle`: \
                    \(inTheTurn.record.map { String($0.idle) } ?? "no record"); the journal's lines of the open: \(began.opens); \
                    frames owed from the key: \(began.owedFrames); paint holds begun from the key: \(began.holds) (the pane kept a \
                    view at the return of the key's call: \(holdsAtTheReturn)); the page view has the context of the key: \
                    \(Self.screen(took?.model.newTab) == Self.screen(keyPage)) (folder \(took?.model.newTab?.cwd ?? "none"), the key gives \
                    \(keyPage.cwd ?? "none")); the pool kept its page: \(pool.spare?.view === spare); the first page's tab kept \
                    its page view: \(firstStays); the first page had painted before the key: \(firstPainted); the pool had \(inThePool) \
                    pages at the key, \(standing.count) of them standing as the key's screen
                    """)
                // Each expectation reads a Bool or a count made here: a failed one then prints that value, not a page view.
                let record = inTheTurn.record, tookInTheCall = inTheTurn.took === spare, tookThePools = took === spare
                let saysSpare = record?.spare == true && record?.idle == false, saysIdle = record?.idle == true && record?.spare == false
                let hasKeysContext = Self.screen(took?.model.newTab) == Self.screen(keyPage)
                let firstAsItWas = firstStays && first.isUntouchedNewTab && Self.screen(first.model.newTab) != Self.screen(keyPage)
                let poolsScreenStays = Self.screen(spare.model.newTab) == drawn, poolOwes = spare.owesNewTabFrame, poolKept = pool.spare?.view === spare
                let opens = began.opens, owedFrames = began.owedFrames, holds = began.holds
                if stands {
                    let line = "new-tab open page=spare refit=\(record?.refit == true ? 1 : 0) cross_window=0"
                    #expect(tookInTheCall && tookThePools, "the new tab did not take the pool's page, which drew the key's context and owed no frame of it (at the return of the key's call: \(tookInTheCall), after one frame: \(tookThePools))")
                    #expect(saysSpare, "the record of the open does not say `spare` and not `idle`")
                    #expect(opens == [line], "the journal does not have the one line of an open that took the pool's page: \(opens)")
                    #expect(firstAsItWas, "the idle page did not stay with its tab as it was")
                    #expect(owedFrames == 0, "\(owedFrames) frames are owed from the key by a page view that took another screen")
                    #expect(holds == 0 && !holdsAtTheReturn, "the pane began \(holds) paint holds from the key (it kept a view at the return of the key's call: \(holdsAtTheReturn))")
                    #expect(poolsScreenStays && !poolOwes, "the adoption changed the screen that the pool's page drew before the key, or the page owes a frame after it")
                    return
                }
                let oneIdleLine = opens.count == 1 && opens.first?.hasPrefix("new-tab open page=idle ") == true
                #expect(oneIdleLine, "the journal does not have the one line of an open that took an idle page: \(opens)")
                #expect(wasThere && !tookThePools, "the new tab did not take a page view that was there before the key and is not the pool's")
                #expect(saysIdle, "the record of the open does not say `idle` and not `spare`")
                #expect(hasKeysContext, "the page view that the new tab took does not have the context that the key gives")
                #expect(poolKept && poolsScreenStays, "the pool gave its page away, or its page changed its screen, at a key whose tab took an idle page view")
                return
            }
            NewTabOpenFramesTests.useEachNewTabPage(services) // the pool's path: no idle page that the key's tab takes first
            NewTabPage.open(in: pane, seed: nil)
            #expect(pool.spare?.view !== spare, "Cmd-T did not adopt the parked spare")
            #expect(Self.screen(spare.model.newTab) == drawn, "the adoption changed the screen the spare drew before the key")
            #expect(!spare.model.newTabPrepared, "after Cmd-T the context is the tab's: its handshake may name its folder")
        }
    }
}
