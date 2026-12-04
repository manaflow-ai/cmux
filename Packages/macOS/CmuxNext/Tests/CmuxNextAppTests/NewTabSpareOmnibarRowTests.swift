import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextBrowser
import CmuxNextDaemon
import CmuxNextTestSupport
import Foundation
import Testing

/// NEW TAB 60 MS: a New Tab key that took the parked spare built the page's omnibar row (`NewTabOmnibarRow`, a
/// browser tab's `BrowserChromeView`) in the key's own turn: 13 of 103 samples under `NewTabPage.open`. The pool
/// puts the row on the spare when its warm parks it (`NewTabSparePool`), for no tab yet.
///
/// The key's show builds no row: the new tab shows the spare with the row it parked with, now for the new tab's key,
/// in the key's own turn.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"),
                  .closesItsWindows)
struct NewTabSpareOmnibarRowTests {
    @Test func cmdTShowsTheParkedSparesRowAndBuildsNoneInItsTurn() async throws {
        try await PasswordManagerRouteTests.withApp { services, _ in
            services.agentTabs.localHost = AgentSessionRef.host(installID: "cn-spare-row")
            try #require(services.agentTabs.canHostChat, "this build has no New Tab page")
            let (window, pane) = try await NewTabOpenFramesTests.focusedPane(services)
            let folder = FileManager.default.temporaryDirectory.appending(path: "spare-row-\(UUID().uuidString.prefix(8))")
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
            // An inert page stands in for WebKit's: the pool's own parking and prepare run.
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
            let parked = try #require(spare.topBar.view as? NewTabOmnibarRow, "the pool parked its spare with no omnibar row")
            #expect(parked.superview === spare && parked.key.isEmpty, "the parked spare's row is out of the spare, or names a tab before a tab took it")

            // The key, and the read in its turn (no suspension point between them).
            NewTabOpenFramesTests.useEachNewTabPage(services) // the pool's path: no idle page that the key's tab takes first
            let left = pane.currentTabKey
            NewTabPage.open(in: pane, seed: nil)
            let key = pane.currentTabKey.flatMap { $0 == left ? nil : $0 }
            let took = key.flatMap { services.agentTabs.existingView($0) }
            let row = spare.topBar.view as? NewTabOmnibarRow
            print("""
                NewTabSpareOmnibarRowTests: the key took the spare: \(took === spare); the shown row is the one the spare \
                parked with: \(row === parked); row key \(row?.key ?? "none"), tab key \(key ?? "none"); row in the \
                spare: \(row?.superview === spare)
                """)
            try #require(took === spare, "the path under test did not run: the key did not take the parked spare")
            #expect(row === parked, "the key's turn built another omnibar row for the spare it took")
            #expect(row != nil && row?.superview === spare && row?.key == key, "the new tab does not show its omnibar row for its key in the key's turn")
        }
    }
}
