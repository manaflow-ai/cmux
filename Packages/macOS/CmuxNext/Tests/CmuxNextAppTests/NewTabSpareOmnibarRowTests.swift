import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextBrowser
import CmuxNextDaemon
import CmuxNextTestSupport
import Foundation
import Testing

/// NEW TAB 60 MS: a New Tab key that took the parked spare built the page's omnibar row (`NewTabOmnibarRow`, a
/// browser tab's `BrowserChromeView`) in the key's own turn: 13 of 103 samples under `NewTabPage.open`. The pool now
/// builds the row at its idle prepare, in no view tree (`AgentPaneTopBar.ahead`), and the key's show takes it.
///
/// `prepared` true: after the pool's prepare, the key builds no row in its turn, and the tab shows the spare with its
/// row over it, for the new tab's key, in that same turn. `prepared` false: the test drops the row made ahead (a key
/// faster than the prepare; an empty pool's cold page takes the same build at its show), and the key's show still
/// builds the row and shows it in its turn (the fallback).
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"),
                  .closesItsWindows)
struct NewTabSpareOmnibarRowTests {
    @Test(arguments: [true, false]) func cmdTShowsTheRowMadeAheadAndBuildsNoneInItsTurn(prepared: Bool) async throws {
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
            try await PasswordManagerRouteTests.until({ spare.topBar.ahead is NewTabOmnibarRow }, within: .seconds(5),
                                                      report: { "the pool's prepare made no row ahead for its spare" })
            let ahead = try #require(spare.topBar.ahead)
            #expect(ahead.superview == nil && spare.topBar.view == nil, "the row made ahead is in a view tree, or the spare shows a bar")
            if !prepared { spare.topBar.ahead = nil }

            // The key, and the read in its turn (no suspension point between them).
            NewTabOpenFramesTests.useEachNewTabPage(services) // the pool's path: no idle page that the key's tab takes first
            let (builds, left) = (pool.omnibarRowBuilds, pane.currentTabKey)
            NewTabPage.open(in: pane, seed: nil)
            let key = pane.currentTabKey.flatMap { $0 == left ? nil : $0 }
            let took = key.flatMap { services.agentTabs.existingView($0) }
            let row = spare.topBar.view as? NewTabOmnibarRow
            print("""
                NewTabSpareOmnibarRowTests prepared \(prepared): the key took the spare: \(took === spare); rows built in the \
                key's turn: \(pool.omnibarRowBuilds - builds); the shown row is the one made ahead: \(row === ahead); \
                row key \(row?.key ?? "none"), tab key \(key ?? "none"); row in the spare: \(row?.superview === spare)
                """)
            try #require(took === spare, "the path under test did not run: the key did not take the parked spare")
            #expect(pool.omnibarRowBuilds - builds == (prepared ? 0 : 1),
                    "the key's turn built \(pool.omnibarRowBuilds - builds) omnibar rows (want \(prepared ? 0 : 1))")
            #expect(row != nil && row?.superview === spare && row?.key == key, "the new tab does not show its omnibar row for its key in the key's turn")
            #expect(prepared ? row === ahead : row !== ahead, "the shown row is not the one the \(prepared ? "prepare" : "fallback") made")
            #expect(spare.topBar.ahead == nil, "the spare still holds a row made ahead after its show")
        }
    }
}
