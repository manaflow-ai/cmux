import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextTestSupport
import Foundation
import Testing

/// NEW TAB 60 MS: in a sample of tab switches, the parked New Tab spare built the whole New Tab page of the target pane
/// (its bar's places: open tabs, workspaces, favicons, history) after each tab selection, because the pool's target
/// included the selected tab. Tabs of one folder give the same New Tab screen, so a selection among them must build no
/// page. And Cmd-T must take the spare in the key's turn, with the next spare and its page later, never in that turn.
///
/// The row runs the app on a same-tree daemon, with an inert page in place of WebKit's (as `NewTabSpareContextTests`):
/// the pool's own parking, fitting and prepare run. The focused pane holds three terminal tabs of one folder.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"),
                  .closesItsWindows)
struct NewTabSpareSelectionTests {
    static let selections = 20

    @Test func selectionsInOneFolderBuildNoSparePageAndCmdTTakesTheSpareInItsTurn() async throws {
        try await PasswordManagerRouteTests.withApp { services, _ in
            services.agentTabs.localHost = AgentSessionRef.host(installID: "cn-spare-selection")
            try #require(services.agentTabs.canHostChat, "this build has no New Tab page")
            try await PasswordManagerRouteTests.until({ !services.windows.registry.isLaunching }, within: .seconds(60))
            let controller = try #require(services.windows.active)
            let window = try #require(controller.window)
            window.orderFrontRegardless()
            let folder = FileManager.default.temporaryDirectory.appending(path: "spare-selection-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let html = folder.appending(path: "index.html")
            try Data("<html><body>New Tab spare fixture</body></html>".utf8).write(to: html)
            let pool = services.newTabSpares
            var made: [AgentPaneView] = []
            defer {
                pool.makeSpare = nil
                pool.dropAll()
                made.forEach { $0.close() }
                try? FileManager.default.removeItem(at: folder)
            }
            let workspace = try await services.windows.createWorkspace(WorkspaceSpawn(cwd: folder.path, name: "spare-selection", command: "/bin/sh"),
                                                                       into: controller.state.id)
            services.windows.show(workspaceID: workspace, in: controller.state)
            @MainActor func terminals(_ pane: PaneController) -> [TabModel] {
                pane.pane.tabs.filter { $0.kind == .pty && !ProvisionalTab.isProvisional(surface: $0.surface) }
            }
            try await PasswordManagerRouteTests.until({
                guard controller.state.workspaceID == workspace,
                      let pane = controller.content?.panes.values.first(where: { !terminals($0).isEmpty }) else { return false }
                if controller.content?.focusedPane !== pane { controller.focus.send(.focusPane(pane.paneKey, source: controller.focus.intent)) }
                return controller.content?.focusedPane === pane
            }, report: { "setup: the workspace's terminal pane does not get the focus" })
            let pane = try #require(controller.content?.focusedPane)
            for count in 2...3 {
                pane.newTerminalTab(cwd: folder.path)
                try await PasswordManagerRouteTests.until({ terminals(pane).count >= count }, report: { "setup: the daemon made no terminal tab \(count)" })
            }
            let keys = terminals(pane).map(\.id)
            // Each tab gives the New Tab page the same folder (NewTabPageMachine), once the daemon named it.
            @MainActor func folders() -> Set<String?> { Set(terminals(pane).map { NewTabPageMachine(services, selected: $0, pane: pane).cwd }) }
            try await PasswordManagerRouteTests.until({
                keys.allSatisfy { key in pane.orderedIDs.contains { $0.rawValue == key } } && folders().count == 1 && !folders().contains(nil)
            }, report: { "setup: the tabs give the New Tab page the folders \(folders())" })

            // An inert page stands in for WebKit's.
            pool.dropAll()
            pool.makeSpare = { page in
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
            spare.model.hasHandshake = true
            spare.model.markPainted()
            let keyPage = NewTabPage.page(services, selected: pane.selectedTab, window: window, pane: pane, paletteActions: false)
            try await PasswordManagerRouteTests.until({ spare.model.newTab?.cwd == keyPage.cwd && spare.model.newTabPrepared },
                                                      report: { "the parked spare draws folder \(spare.model.newTab?.cwd ?? "nil"), Cmd-T gives \(keyPage.cwd ?? "nil")" })

            // Selections among the three tabs: after each, the pool looks at its spare once the layout is still (the layout's
            // settle and the pool's prepare timer run on the system clock: no test clock reaches them, so the row waits).
            let (checks, pages) = (pool.prepareChecks, pool.pagePrepares)
            for index in 0..<Self.selections {
                let looked = pool.prepareChecks
                try await NewTabHoldMovesItsPageTests.show(keys[(index + 1) % keys.count], in: pane, services)
                try await PasswordManagerRouteTests.until({ pool.prepareChecks > looked }, within: .seconds(5),
                                                          report: { "selection \(index + 1): the pool did not look at its spare" })
            }
            print("NewTabSpareSelectionTests: \(Self.selections) selections, pool checks \(pool.prepareChecks - checks), pages built \(pool.pagePrepares - pages)")
            try #require(pool.prepareChecks > checks, "the path under test did not run: no selection made the pool look at its spare")
            #expect(pool.pagePrepares == pages, "\(Self.selections) selections in one folder built \(pool.pagePrepares - pages) New Tab pages for the spare")
            #expect(pool.spare?.view === spare && spare.model.newTab?.cwd == keyPage.cwd, "the spare changed in the selections")

            // Cmd-T: the tab takes the spare, and the page is in the window, in the key's turn; nothing more is built then.
            NewTabOpenFramesTests.useEachNewTabPage(services) // the pool's path: no idle page that the key's tab takes first
            let (before, left, looked) = (made.count, pane.currentTabKey, pool.prepareChecks)
            NewTabPage.open(in: pane, seed: nil)
            let took = pane.currentTabKey.flatMap { $0 == left ? nil : services.agentTabs.existingView($0) }
            #expect(pool.spare?.view !== spare && took === spare, "Cmd-T did not take the parked spare in its turn")
            #expect(spare.window === window && !spare.isHiddenOrHasHiddenAncestor, "the taken spare is not shown in the window in the key's turn")
            #expect(made.count == before && pool.prepareChecks == looked, "the key's turn made a spare or prepared a page")
            try await PasswordManagerRouteTests.until({ made.count == before + 1 }, within: .seconds(3), report: { "no next spare after the open settled" })
        }
    }
}
