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

    /// The row is for the pool's path. The app starts on a New Tab page that the person did not touch, and the tab
    /// of a New Tab key takes that page's view before the pool's spare (`AgentTabStore.idlePage`). So the row counts
    /// each New Tab page of the app as used before its key (`NewTabOpenFramesTests.useEachNewTabPage`).
    ///
    /// `used` false, the second form (`NewTabHoldMovesItsPageTests.theIdlePage`): the app's first New Tab page stays
    /// untouched, and the window then shows the row's workspace, so no window shows that page. Want: the tab of the
    /// key in the row's terminal pane takes a page view that was there before the key and is not the pool's, that
    /// page view then has the context that the key gives (the focused pane's folder), and the pool keeps its page
    /// with the screen that it drew.
    @Test(arguments: [true, false]) func theParkedSpareDrawsTheFocusedPanesContextBeforeCmdT(used: Bool) async throws {
        try await PasswordManagerRouteTests.withApp { services, _ in
            services.agentTabs.localHost = AgentSessionRef.host(installID: "cn-spare-context")
            try #require(services.agentTabs.canHostChat, "this build has no New Tab page")
            try await PasswordManagerRouteTests.until({ !services.windows.registry.isLaunching }, within: .seconds(60))
            let controller = try #require(services.windows.active)
            let window = try #require(controller.window)
            window.orderFrontRegardless()
            // The second form: the app's first New Tab page, read while its window still shows it.
            var first: AgentPaneView?
            if !used {
                let start = try await NewTabOpenFramesTests.focusedPane(services).1
                first = try await NewTabHoldMovesItsPageTests.theIdlePage(of: start, services)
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
                guard let view = AgentPaneView(model: model, source: .engine(html.deletingLastPathComponent())) else { return nil }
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
            spare.model.hasHandshake = true
            spare.model.markPainted()
            // It loads folderless: a spare's handshake keeps its load folder (the chat's start-folder roots), and
            // that folder must be no tab's; the tab's context comes after the load.
            #expect(loaded.allSatisfy { $0.cwd == nil }, "the spare loaded with folder \(loaded.compactMap(\.cwd))")

            // The context Cmd-T gives the page (NewTabPage.open): the focused pane's.
            let keyPage = NewTabPage.page(services, selected: pane.selectedTab, window: window, pane: pane, paletteActions: false)
            try #require(keyPage.cwd != nil, "the focused terminal has no folder for the page")
            try await PasswordManagerRouteTests.until({ Self.screen(spare.model.newTab) == Self.screen(keyPage) && spare.model.newTabPrepared },
                                                      within: .seconds(3),
                                                      report: {
                "the parked spare draws cwd \(spare.model.newTab?.cwd ?? "nil"), home \(spare.model.newTab?.home ?? "nil"); "
                    + "Cmd-T gives cwd \(keyPage.cwd ?? "nil"), home \(keyPage.home ?? "nil")"
            })

            // Cmd-T adopts it, and the screen it drew is the screen the tab gets: no remount after the key.
            let drawn = Self.screen(spare.model.newTab)
            if let first {
                let tabs = services.agentTabs, before = tabs.views.values.map { $0 }, openings = pool.openings.count, left = pane.currentTabKey
                try #require(first.isUntouchedNewTab && Self.screen(first.model.newTab) != Self.screen(keyPage),
                             "setup: the app's first New Tab page is not untouched before the key, or it has the context of the key already")
                NewTabPage.open(in: pane, seed: nil)
                let inTheTurn = NewTabHoldMovesItsPageTests.afterAKey(in: pane, left: left, services, openings: openings)
                await NewTabPageAtItsFrameTests.frame(services)
                let took = pane.currentTabKey.flatMap { $0 == left ? nil : tabs.existingView($0) }
                let wasThere = before.contains { $0 === took }
                print("""
                    NewTabSpareContextTests: the second form, a New Tab key in a terminal pane while no window shows the app's first \
                    New Tab page: the new tab has a page view at the return of the key's call: \(inTheTurn.took != nil), after one \
                    frame: \(took != nil); it is the first page's view: \(took === first), a view that was there before the key: \
                    \(wasThere), the pool's page: \(took === spare); the open's record says `idle`: \
                    \(inTheTurn.record.map { String($0.idle) } ?? "no record"); the page view has the context of the key: \
                    \(Self.screen(took?.model.newTab) == Self.screen(keyPage)) (folder \(took?.model.newTab?.cwd ?? "none"), the key gives \
                    \(keyPage.cwd ?? "none")); the pool kept its page: \(pool.spare?.view === spare)
                    """)
                #expect(wasThere && took !== spare, "the new tab did not take a page view that was there before the key and is not the pool's")
                #expect(inTheTurn.record?.idle == true && inTheTurn.record?.spare == false, "the record of the open does not say `idle` and not `spare`")
                #expect(Self.screen(took?.model.newTab) == Self.screen(keyPage), "the page view that the new tab took does not have the context that the key gives")
                #expect(pool.spare?.view === spare && Self.screen(spare.model.newTab) == drawn, "the pool gave its page away, or its page changed its screen, at a key whose tab took an idle page view")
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
