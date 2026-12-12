import AppKit
@testable import CmuxNextApp
import CmuxNextBrowser
import CmuxNextDaemon
import CmuxNextSettings
import Foundation
import Testing

/// Lawrence 2026-12-06: "hold shift click should just open in split to right". Through the app against a same-tree
/// daemon: a page's Shift-click, with no cmux.json, asks for the disposition cmux's default `browser.links` gives it
/// and opens the link in a new split right of the page, even with `layout.linkPlacement` Same Pane; the next
/// Shift-click opens a tab in that split, never a third pane. The page's own pane gets no tab.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct BrowserShiftClickSplitRightTests {
    @Test func aPagesShiftClickOpensTheSplitOnTheRightAndReusesIt() async throws {
        try await PinnedPageTests.withApp { services, connection in
            let window = try #require(services.windows.active)
            let pane = try #require(window.focusedPane)
            let made = try await connection.newFrontendBrowserTab(url: "https://example.com/inbox", engine: .webkit, in: pane.pane.handle, activate: true)
            let store = services.daemon.store
            try await PinnedPageTests.until({ store.tab(surface: made.surface).map { pane.orderedIDs.map(\.rawValue).contains($0.id) } == true })
            let id = try #require(store.tab(surface: made.surface)).id
            pane.select(StripTabID(id))
            try await PinnedPageTests.until({ services.cache.browsers[id] != nil }, report: { "the page of \(id) was never shown" })
            let page = try #require(services.cache.browsers[id]?.tab)
            services.linkOpener.placement = { .samePane }
            let shift = BrowserLinkClickMapping(BrowserLinkClickSetting.fallback).action(for: .shift).newTabDisposition
            let disposition = try #require(shift, "a Shift-click opens no new tab")
            let before = pane.orderedIDs.count, panes = { window.workspaceContent?.panes.count ?? 0 }
            let right = { window.workspaceContent?.panes.values.first { $0 !== pane } }

            services.cache.pageRequests.browserTab(page, didRequest: .openURL(try #require(URL(string: "https://example.com/mail/1")), disposition))
            try await PinnedPageTests.until({ panes() == 2 && right()?.orderedIDs.count == 1 },
                                            report: { "the Shift-click (\(disposition)) opened no split: \(panes()) panes" })
            services.cache.pageRequests.browserTab(page, didRequest: .openURL(try #require(URL(string: "https://example.com/mail/2")), disposition))
            try await PinnedPageTests.until({ right()?.orderedIDs.count == 2 }, report: { "the second Shift-click opened no tab in the split" })
            #expect(panes() == 2, "the second Shift-click split again")
            #expect(pane.orderedIDs.count == before, "a Shift-click also opened a tab in the page's pane")
        }
    }
}
