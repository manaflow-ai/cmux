import AppKit
@testable import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextBrowserTabs
import CmuxNextDaemon
import CmuxNextSettings
import Foundation
import Testing

/// User 2026-12-01: "cmd click on links behavior in chrome views is bad, rn it opens new tab and immediately
/// switches to it, ideally it just opens it and doens't focus to it (we need to match chrome's behavior)".
/// Chrome's rules, through the app against a same-tree daemon: a page's Command-click (or middle click), with
/// no cmux.json, opens a background tab right after the page, and the next one after that; the page stays
/// selected. Shift-Command-click opens a selected tab right after it; closing that tab selects the next tab
/// (cmux's link-tab close rule, #53051). A click mapped to `linkPlacement` that the placement keeps in the
/// page's own pane opens in the background too. The request is the one both engines send (`BrowserTabIntent.openURL` with the disposition
/// the app's mapping gives the click: `BrowserLinkClickPreference` hands `BrowserLinkClickSetting`'s values
/// to WebKit and Chromium; a `window.open` from the click asks the same through `.adoptTab`).
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct BrowserCmdClickBackgroundTabTests {
    /// The disposition a click with `flags` on `button` asks for under cmux's default `browser.links`.
    private static func disposition(_ flags: NSEvent.ModifierFlags, button: Int = 0) throws -> BrowserNewTabDisposition {
        let mapping = BrowserLinkClickMapping(BrowserLinkClickSetting.fallback)
        return try #require(mapping.action(for: BrowserLinkGesture(flags: flags, button: button)).newTabDisposition,
                            "the click opens no new tab")
    }

    /// The focused pane with the page (selected) and one more tab after it, so "right after the page" and
    /// "at the end" differ; the page's tab id and its page.
    private static func pageWithATabAfterIt(_ services: AppServices, _ connection: DaemonConnection) async throws
        -> (PaneController, String, any BrowserTab) {
        let store = services.daemon.store
        let pane = try #require(services.windows.active?.focusedPane)
        let handle = pane.pane.handle
        let page = try await connection.newFrontendBrowserTab(url: "https://example.com/inbox", engine: .webkit, in: handle, activate: true)
        let end = try await connection.newFrontendBrowserTab(url: "https://example.com/end", engine: .webkit, in: handle, activate: false)
        try await PinnedPageTests.until({ [page, end].allSatisfy { store.tab(surface: $0.surface).map { pane.orderedIDs.map(\.rawValue).contains($0.id) } == true } })
        let id = try #require(store.tab(surface: page.surface)).id
        pane.select(StripTabID(id))
        try await PinnedPageTests.until({ pane.stripModel.selectedID?.rawValue == id && services.cache.browsers[id] != nil },
                                        report: { "the page of \(id) was never shown" })
        return (pane, id, try #require(services.cache.browsers[id]?.tab))
    }

    /// The tabs `pane` lists after `id`, in order.
    private static func after(_ id: String, in pane: PaneController) -> [String] {
        let order = pane.orderedIDs.map(\.rawValue)
        return order.firstIndex(of: id).map { Array(order[($0 + 1)...]) } ?? []
    }

    @Test func commandClickOpensBackgroundTabsRightAfterThePageInOrder() async throws {
        try await PinnedPageTests.withApp { services, connection in
            let (pane, id, page) = try await Self.pageWithATabAfterIt(services, connection)
            let tail = Self.after(id, in: pane), start = pane.orderedIDs.count
            let cmd = try Self.disposition(.command)
            #expect(cmd == .backgroundTab, "Command-click asks for \(cmd), not Chrome's background tab")

            services.cache.pageRequests.browserTab(page, didRequest: .openURL(try #require(URL(string: "https://example.com/mail/1")), cmd))
            try await PinnedPageTests.until({ pane.orderedIDs.count == start + 1 }, report: { "no tab opened in the page's pane: \(pane.orderedIDs)" })
            services.cache.pageRequests.browserTab(page, didRequest: .openURL(try #require(URL(string: "https://example.com/mail/2")), try Self.disposition([], button: 2)))
            try await PinnedPageTests.until({ pane.orderedIDs.count == start + 2 }, report: { "the middle click opened no tab in the page's pane: \(pane.orderedIDs)" })

            let opened = Self.after(id, in: pane).filter { !tail.contains($0) }
            #expect(Self.after(id, in: pane) == opened + tail, "the new tabs are not right after the page, in order: \(pane.orderedIDs)")
            // A background tab has no page until it shows: its record has its address.
            let paths = { opened.map { services.daemon.store.tab(id: $0)?.url.flatMap(URL.init(string:))?.path } }
            try await PinnedPageTests.until({ paths() == ["/mail/1", "/mail/2"] }, report: { "the new tabs are \(paths()), in that order" })
            #expect(pane.stripModel.selectedID?.rawValue == id, "a Command-click switched to its new tab")
            #expect(services.windows.active?.focusedPane === pane, "a Command-click moved the focus to another pane")
        }
    }

    /// A Command-click on a link to a page the pane already shows (the page's own address, a tab after it) opens
    /// one more background tab, as Chrome does; it never does nothing.
    @Test func commandClickToAnOpenPageStillOpensABackgroundTab() async throws {
        try await PinnedPageTests.withApp { services, connection in
            let (pane, id, page) = try await Self.pageWithATabAfterIt(services, connection)
            let before = pane.orderedIDs.count
            services.cache.pageRequests.browserTab(page, didRequest: .openURL(try #require(URL(string: "https://example.com/end")), try Self.disposition(.command)))
            try await PinnedPageTests.until({ pane.orderedIDs.count == before + 1 }, report: { "the Command-click opened nothing: \(pane.orderedIDs)" })
            #expect(pane.stripModel.selectedID?.rawValue == id, "a Command-click switched tabs")
        }
    }

    /// Its close selects by position, the next tab, as every link tab's close does (Lucas, 2026-11-23, #53051:
    /// "link tabs close to the next tab"; TabCloseSelection.linkOpened), not the page as in Chrome.
    @Test func shiftCommandClickSelectsItsTabAndClosingItSelectsTheNextTab() async throws {
        try await PinnedPageTests.withApp { services, connection in
            let (pane, id, page) = try await Self.pageWithATabAfterIt(services, connection)
            let tail = Self.after(id, in: pane), start = pane.orderedIDs.count

            services.cache.pageRequests.browserTab(page, didRequest: .openURL(try #require(URL(string: "https://example.com/mail/3")), try Self.disposition([.command, .shift])))
            try await PinnedPageTests.until({ pane.orderedIDs.count == start + 1 }, report: { "no tab opened: \(pane.orderedIDs)" })
            let child = try #require(Self.after(id, in: pane).first)
            #expect(!tail.contains(child), "the selected tab is not right after the page: \(pane.orderedIDs)")
            try await PinnedPageTests.until({ pane.stripModel.selectedID?.rawValue == child }, report: { "Shift-Command-click did not select its tab" })

            #expect(services.registry.perform("closeTab", invocation: ActionInvocation(target: ActionTargetRef(kind: .tab, id: child), origin: .user)))
            try await PinnedPageTests.until({ !pane.orderedIDs.map(\.rawValue).contains(child) }, report: { "the tab did not close" })
            try await PinnedPageTests.until({ pane.stripModel.selectedID?.rawValue == tail.first },
                                            report: { "closing the link's tab selected \(pane.stripModel.selectedID?.rawValue ?? "nothing"), not the next tab \(tail)" })
        }
    }

    /// `linkPlacement` (a choice for any click) with the link kept in the page's own pane (Same Pane): the page
    /// keeps showing, as the placement's own rule says; the tab is a background tab right after the page.
    @Test func aLinkPlacementKeptInThePagesPaneOpensInTheBackground() async throws {
        try await PinnedPageTests.withApp { services, connection in
            let (pane, id, page) = try await Self.pageWithATabAfterIt(services, connection)
            let tail = Self.after(id, in: pane), start = pane.orderedIDs.count
            services.linkOpener.placement = { .samePane }

            services.cache.pageRequests.browserTab(page, didRequest: .openURL(try #require(URL(string: "https://example.com/mail/4")), .linkPlacement))
            try await PinnedPageTests.until({ pane.orderedIDs.count == start + 1 }, report: { "no tab opened: \(pane.orderedIDs)" })
            let child = try #require(Self.after(id, in: pane).first)
            #expect(!tail.contains(child), "the tab is not right after the page: \(pane.orderedIDs)")
            // Watch past the create: a selection that follows the tab shows up within its settle.
            let until = ContinuousClock.now + .seconds(1)
            var switched = false
            while ContinuousClock.now < until {
                if pane.stripModel.selectedID?.rawValue != id { switched = true }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(!switched, "the link's tab took the selection from its page")
        }
    }
}
