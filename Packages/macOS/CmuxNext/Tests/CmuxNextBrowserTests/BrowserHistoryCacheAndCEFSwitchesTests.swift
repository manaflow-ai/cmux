import Foundation
import Testing
@testable import CmuxNextBrowser

@MainActor @Suite struct BrowserHistoryCacheAndCEFSwitchesTests {
    @Test func inMemoryHistoryCachesSortedOrderAndInvalidatesOnMutations() {
        let t1 = Date(timeIntervalSince1970: 1_000)
        let t2 = Date(timeIntervalSince1970: 2_000)
        let t3 = Date(timeIntervalSince1970: 3_000)
        let urlA = URL(string: "https://example.com/a")!
        let urlB = URL(string: "https://example.com/b")!
        let urlC = URL(string: "https://example.com/c")!

        let history = InMemoryBrowserHistory(entries: [
            BrowserHistoryEntry(url: urlA, title: "A", visitCount: 1, lastVisit: t1),
            BrowserHistoryEntry(url: urlB, title: "B", visitCount: 1, lastVisit: t2),
        ])
        #expect(history.entries.map(\.url) == [urlB, urlA])
        // Repeated read returns the cached sorted order.
        #expect(history.entries.map(\.url) == [urlB, urlA])

        // Mutation invalidates the cache immediately.
        history.recordVisit(url: urlC, title: "C", at: t3)
        #expect(history.entries.map(\.url) == [urlC, urlB, urlA])

        history.updateTitle("B Updated", for: urlB)
        #expect(history.entries.first { $0.url == urlB }?.title == "B Updated")

        history.removeEntry(for: urlB)
        #expect(history.entries.map(\.url) == [urlC, urlA])
    }

    @Test(arguments: ["com.cmuxterm.app.next", "com.cmuxterm.app.nightly", "com.cmuxterm.app.debug.tag"])
    func cefSwitchesDisablePrerender2AndBoundBackForwardCache(bundle: String) {
        let switches = CEFSwitches.current(forkAPIVersion: 40, bundleIdentifier: bundle, environment: [:])
        #expect(switches.arguments.contains(CEFSwitches.prerender2Off))
        #expect(switches.arguments.contains(CEFSwitches.backForwardCacheBounded))
    }
}
