import AppKit
@testable import CmuxNextBrowser
import Foundation
import Testing

/// RFD 0125 D5: an agent's visits never colour the person's links as visited. Chromium added every visit of
/// every tab to the visited-link tables `:visited` reads, so a link only an agent opened turned purple in the
/// person's pages. The fork marks a tab's visits as an agent's (`cmux_tab_set_history_actor`, API 37,
/// manaflow-ai/cef#50); the app marks a live tab when an agent first touches it, and a tab marked before its
/// browser exists when the browser attaches, before its first load. WebKit's side is `WebKitVisitedLinks`.
extension CEFSparePageSuites {
    @MainActor @Suite struct CEFAgentHistoryActorTests {
        typealias Fixture = CEFSparePageSuites.CEFSparePageTests

        @Test func aLiveTabAnAgentTakesAddsNoVisitedLinks() throws {
            let (runtime, root) = try Fixture.runtime()
            defer { Fixture.tearDown(runtime, root) }
            let (_, tab, _) = try Fixture.liveHost(runtime)
            #expect(SpareSpy.historyActors.isEmpty, "a person's tab keeps its visited links")

            tab.markAgentDriven()
            #expect(SpareSpy.historyActors.map(\.browser) == [10])
            #expect(SpareSpy.historyActors.map(\.agent) == [1])
            tab.markAgentDriven()
            #expect(SpareSpy.historyActors.count == 1, "set once")
        }

        /// An agent's read marks the tab too: a page it only reads is still its visit, as on WebKit.
        @Test func anAgentsReadMarksTheTab() throws {
            let (runtime, root) = try Fixture.runtime()
            defer { Fixture.tearDown(runtime, root) }
            let (_, tab, _) = try Fixture.liveHost(runtime)
            tab.markAgentReading()
            #expect(SpareSpy.historyActors.map(\.agent) == [1])
        }

        @Test func aTabMarkedBeforeItsBrowserExistsIsMarkedBeforeItsFirstLoad() throws {
            let (runtime, root) = try Fixture.runtime()
            defer { Fixture.tearDown(runtime, root) }
            let host = CEFPaneHost(key: CEFPaneKey(pane: BrowserPaneID(rawValue: UUID().uuidString), profile: .default), runtime: runtime)
            host.endOfTurn = { $0() }
            let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            let tab = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
            tab.markAgentDriven()
            tab.load(URL(string: "https://example.com/")!)
            host.add(tab)
            host.present(tab, in: container)
            host.createDeferred()
            #expect(SpareSpy.historyActors.isEmpty, "no browser yet")

            SpareSpy.windows[10] = 1
            runtime.handle(.afterCreated(browser: 10, request: try #require(runtime.pendingWindows.keys.first), window: 1))
            #expect(SpareSpy.historyActors.map(\.browser) == [10])
            let marked = try #require(SpareSpy.log.firstIndex(of: "history-actor 10 1"))
            if let load = SpareSpy.log.firstIndex(of: "load 10") {
                #expect(marked < load, "marked before the page loads: \(SpareSpy.log)")
            }
        }

        @Test func aPersonsTabIsNeverMarked() throws {
            let (runtime, root) = try Fixture.runtime()
            defer { Fixture.tearDown(runtime, root) }
            let (_, tab, _) = try Fixture.liveHost(runtime)
            tab.load(URL(string: "https://example.com/")!)
            #expect(SpareSpy.historyActors.isEmpty)
        }
    }
}
