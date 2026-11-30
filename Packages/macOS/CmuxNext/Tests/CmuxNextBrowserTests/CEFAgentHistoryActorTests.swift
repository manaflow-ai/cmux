import AppKit
@testable import CmuxNextBrowser
import Foundation
import Testing

/// An agent's visits never color the person's links (RFD 0125 D5): on fork API 37 an agent-driven tab is marked
/// once (`cmux_tab_set_history_actor`), so the fork records its visits as an actor's (no visited link, no Most
/// Visited). An older engine is never asked.
extension CEFSparePageSuites {
    @MainActor @Suite struct CEFAgentHistoryActorTests {
        typealias Fixture = CEFSparePageSuites.CEFSparePageTests

        @Test func aLiveTabAnAgentTakesIsMarkedOnce() throws {
            let (runtime, root) = try Fixture.runtime(forkAPI: 37)
            defer { Fixture.tearDown(runtime, root) }
            let (_, tab, _) = try Fixture.liveHost(runtime)
            #expect(SpareSpy.historyActors.isEmpty, "a person's tab keeps its visits")

            tab.markAgentDriven()
            #expect(SpareSpy.historyActors.map(\.browser) == [10])
            #expect(SpareSpy.historyActors.map(\.isAgent) == [1])
            tab.markAgentDriven()
            #expect(SpareSpy.historyActors.count == 1, "set once")
        }

        @Test func anEngineBeforeAPI37IsNeverAsked() throws {
            let (runtime, root) = try Fixture.runtime()
            defer { Fixture.tearDown(runtime, root) }
            let (_, tab, _) = try Fixture.liveHost(runtime)
            tab.markAgentDriven()
            #expect(SpareSpy.historyActors.isEmpty)
        }

        @Test func aTabMarkedBeforeItsBrowserExistsIsMarkedWhenItAttaches() throws {
            let (runtime, root) = try Fixture.runtime(forkAPI: 37)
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
        }
    }
}
