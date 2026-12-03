import AppKit
@testable import CmuxNextBrowser
import Foundation
import Testing

/// Lawrence, 2026-12-01 (video, Gmail): "i think we unload websites way too fast". A Cmd-click on a mail made Gmail
/// open a tab (`window.open`, same site, with opener). Chromium inserted that tab into the pane's page window as the
/// window's active tab at once, and a page window draws its active tab, so Gmail's pane, with Gmail's tab still
/// selected, showed the new tab's blank page for half a second until the new tab's own tab came. Gmail was a hidden
/// page all that time (Chromium hides a window's other tabs), so when the person closed the new tab its page area
/// was blank until Gmail drew again. Chrome shows the new tab and its strip entry together. A sized popup already
/// gives its opener the pane back on the next turn (`adoptPopup`); a tab now does too, until its own tab shows.
extension CEFSparePageSuites {
    @MainActor @Suite struct CEFPageOpenedTabOpenerTests {
        typealias Fixture = CEFSparePageSuites.CEFSparePageTests

        @Test(arguments: [BrowserNewTabDisposition.foregroundTab, .backgroundTab, .linkPlacement, .newWindow])
        func aTabAPageOpensLeavesTheOpenersPaneOnTheOpenerUntilItsOwnTabShows(_ disposition: BrowserNewTabDisposition) async throws {
            let (runtime, root) = try Fixture.runtime()
            defer { Fixture.tearDown(runtime, root) }
            let (host, opener, container) = try Fixture.liveHost(runtime)
            let delegate = IntentRecorder()
            opener.delegate = delegate
            // Chromium made browser 40 in the opener's window, as its active tab (a foreground tab's insertion).
            SpareSpy.windows[40] = 1
            SpareSpy.clearRecords()

            host.adoptChromiumTab(browser: 40, disposition: disposition)
            let child = try #require(runtime.tabsByBrowser[40])
            #expect(delegate.intents.count == 1, "the opener announced the new tab")
            for _ in 0..<20 where SpareSpy.activated.isEmpty { await Task.yield() }
            #expect(SpareSpy.activated == [10], "the opener's page is the window's active tab again: its pane draws it")
            #expect(host.visibleTab === opener)

            // The new tab's own tab shows: now it takes the pane.
            host.present(child, in: container)
            #expect(SpareSpy.activated.last == 40)
            #expect(host.visibleTab === child)
        }
    }
}

/// Records the intents a page asks its host for.
@MainActor private final class IntentRecorder: BrowserTabDelegate {
    var intents: [BrowserTabIntent] = []
    func browserTab(_ tab: any BrowserTab, didRequest intent: BrowserTabIntent) { intents.append(intent) }
}
