import AppKit
@testable import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextWakeupsTestSupport
import Foundation
import Testing

/// 2026-12-07: Cmd-W on a pane's last Chromium tab kept the tab, and so the pane, on screen while the page ran its
/// beforeunload: the page area emptied, the address row and the tab stayed, and the pane collapsed 20 refreshes after
/// the key. Every Chromium tab waited that renderer round trip in its strip, because Chromium does not say before it
/// runs a page's beforeunload whether there is one (`BrowserTabCloseWaitsForPageTests`, which still holds for a page
/// that can ask).
///
/// Chromium shows "Leave site?" only to a page that has had user activation. A tab whose page the host gave none
/// (`BrowserUserClosing.userCloseCanAsk` false: no press, no key, no agent input) cannot ask, so one such tab closed
/// alone leaves its strip in the key's turn, a pane it empties with it, while its page closes out of sight, still the
/// daemon's with its page. Should the page ask after all (it comes forward, as Chromium's does) or say nothing for
/// `PageClosingTabs.limit`, its tab is back at its place, the same page.
///
/// A pane such a tab empties still shows the tab's page while it leaves (its neighbours move into its room over it), so
/// that page is asked to close once the pane is gone, not in the key's turn: asked then, it closed a few frames before
/// its pane left, and one frame showed the pane whole with its page area emptied (film of 2026-12-08).
///
/// The page that decides is the injected `pageDecidesClose`, the page that cannot ask the injected
/// `pageClosing.canAsk`; the page's own close is the `.close` request BrowserPageRequests gets (as
/// `CEFTab.browserDidClose` sends it), its question the `.activate` one (as `CEFTab.beforeUnloadAsked` sends it for a
/// page not shown). Through the app against a same-tree daemon.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct UnusedPageTabClosesAtOnceTests {
    /// Cmd-W on the tab of a page that cannot ask: it leaves its strip in the press's turn, still the daemon's with its
    /// page; its page's close closes it then, and it never shows again on the way.
    @Test func itsTabLeavesItsStripInThePresssTurnAndClosesWithItsPage() async throws {
        try await PinnedPageTests.withApp { services, connection in
            let store = services.daemon.store
            let pane = try #require(services.windows.active?.focusedPane)
            let handle = pane.pane.handle
            let kept = try await connection.newFrontendBrowserTab(url: "https://example.com/kept", engine: .webkit, in: handle, activate: false)
            let closed = try await connection.newFrontendBrowserTab(url: "https://example.com/read", engine: .webkit, in: handle, activate: true)
            try await PinnedPageTests.until({ [kept, closed].allSatisfy { store.tab(surface: $0.surface).map { pane.orderedIDs.map(\.rawValue).contains($0.id) } == true } })
            let id = try #require(store.tab(surface: closed.surface)).id
            pane.select(StripTabID(id))
            try await PinnedPageTests.until({ services.cache.browsers[id] != nil }, report: { "the page of \(id) was never made" })
            let page = try #require(services.cache.browsers[id]?.tab)
            let order = pane.orderedIDs
            let undo = try #require(services.closedTabs?.undoToasts)
            var deciding: Set<String> = [id]
            undo.pageDecidesClose = { _, tab in deciding.contains(tab.rawValue) }
            undo.pageClosing.canAsk = { _ in false }

            #expect(services.registry.perform("closeTab", invocation: ActionInvocation(target: ActionTargetRef(kind: .tab, id: id), origin: .user)))
            #expect(pane.orderedIDs == order.filter { $0.rawValue != id }, "the tab stayed in its strip for its page's round trip: \(pane.orderedIDs) of \(order)")
            #expect(pane.stripModel.selectedID != nil && pane.stripModel.selectedID?.rawValue != id, "no other tab was selected in the press's turn")
            #expect(undo.pageClosing.hides(id))
            #expect(store.liveTreeLists(tab: id) == true, "the tab was closed before its page closed")
            #expect(services.cache.browsers[id]?.tab === page, "the page was let go with its hidden tab")

            // The page closes: its tab closes then, and is never shown again on the way.
            deciding.remove(id)
            services.cache.pageRequests.browserTab(page, didRequest: .close)
            #expect(!pane.orderedIDs.map(\.rawValue).contains(id), "the page's close showed its tab again")
            #expect(!undo.pageClosing.hides(id))
            try await PinnedPageTests.until({ store.liveTreeLists(tab: id) == false }, within: .seconds(4),
                                            report: { "the page's close did not close its tab: \(store.pane(handle)?.tabs.map(\.id) ?? [])" })
            #expect(!pane.orderedIDs.map(\.rawValue).contains(id))
            #expect(store.tab(surface: kept.surface) != nil, "the other tab closed")
        }
    }

    /// A page that can ask (the host gave it input) keeps its tab in place for the page's answer, selected, with the
    /// one that cannot beside it: the switch is the page's, not the gesture's.
    @Test func aPageThatCanAskKeepsItsTabInPlace() async throws {
        try await PinnedPageTests.withApp { services, connection in
            let store = services.daemon.store
            let pane = try #require(services.windows.active?.focusedPane)
            let handle = pane.pane.handle
            let kept = try await connection.newFrontendBrowserTab(url: "https://example.com/kept", engine: .webkit, in: handle, activate: false)
            let used = try await connection.newFrontendBrowserTab(url: "https://example.com/form", engine: .webkit, in: handle, activate: true)
            try await PinnedPageTests.until({ [kept, used].allSatisfy { store.tab(surface: $0.surface).map { pane.orderedIDs.map(\.rawValue).contains($0.id) } == true } })
            let id = try #require(store.tab(surface: used.surface)).id
            pane.select(StripTabID(id))
            try await PinnedPageTests.until({ services.cache.browsers[id] != nil }, report: { "the page of \(id) was never made" })
            let page = try #require(services.cache.browsers[id]?.tab)
            let order = pane.orderedIDs
            let undo = try #require(services.closedTabs?.undoToasts)
            undo.pageDecidesClose = { _, tab in tab.rawValue == id }
            undo.pageClosing.canAsk = { $0 === page }

            #expect(services.registry.perform("closeTab", invocation: ActionInvocation(target: ActionTargetRef(kind: .tab, id: id), origin: .user)))
            #expect(pane.orderedIDs == order, "a tab whose page can ask left its strip before the page answered: \(pane.orderedIDs) for \(order)")
            #expect(pane.stripModel.selectedID?.rawValue == id)
            #expect(!undo.pageClosing.hides(id))
            #expect(undo.pageClosing.contains(id), "the page does not count as deciding")
            #expect(store.liveTreeLists(tab: id) == true)
        }
    }

    /// The page asks after all ("Leave site?": activation from a source the host does not see) and the person stays:
    /// the tab is back at its place, selected, with the same page (no new page, no reload), and nothing closes it or
    /// takes it out again later without asking.
    @Test func aHiddenPageThatAsksAfterAllHasItsTabBackWithItsPageAndKeepsItWhenThePersonStays() async throws {
        try await PinnedPageTests.withApp { services, connection in
            let store = services.daemon.store
            let pane = try #require(services.windows.active?.focusedPane)
            let handle = pane.pane.handle
            let kept = try await connection.newFrontendBrowserTab(url: "https://example.com/kept", engine: .webkit, in: handle, activate: false)
            let asking = try await connection.newFrontendBrowserTab(url: "https://example.com/form", engine: .webkit, in: handle, activate: true)
            try await PinnedPageTests.until({ [kept, asking].allSatisfy { store.tab(surface: $0.surface).map { pane.orderedIDs.map(\.rawValue).contains($0.id) } == true } })
            let id = try #require(store.tab(surface: asking.surface)).id
            pane.select(StripTabID(id))
            try await PinnedPageTests.until({ services.cache.browsers[id] != nil }, report: { "the page of \(id) was never made" })
            let page = try #require(services.cache.browsers[id]?.tab)
            let order = pane.orderedIDs
            let undo = try #require(services.closedTabs?.undoToasts)
            undo.pageDecidesClose = { _, tab in tab.rawValue == id }
            undo.pageClosing.canAsk = { _ in false }

            #expect(services.registry.perform("closeTab", invocation: ActionInvocation(target: ActionTargetRef(kind: .tab, id: id), origin: .user)))
            #expect(!pane.orderedIDs.map(\.rawValue).contains(id))
            // The page asks: it comes forward, as a Chromium page not shown does before its question.
            services.cache.pageRequests.browserTab(page, didRequest: .activate)
            #expect(pane.orderedIDs == order, "the asking tab is not back at its place: \(pane.orderedIDs) for \(order)")
            #expect(pane.stripModel.selectedID?.rawValue == id, "the asking tab is not selected")
            #expect(!undo.pageClosing.hides(id))
            // The person answers Stay: the page never closes. Watch past the limit a silent page's tab comes back at.
            var left = false
            let until = ContinuousClock.now + PageClosingTabs.limit + .seconds(2)
            while ContinuousClock.now < until {
                if pane.orderedIDs != order || pane.stripModel.selectedID?.rawValue != id { left = true }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(!left, "the asking tab left its strip or its selection again")
            #expect(pane.orderedIDs == order)
            #expect(services.cache.browsers[id]?.tab === page, "the tab got a new page (reloaded)")
            #expect(store.liveTreeLists(tab: id) == true, "a page that asks was closed without the person's Leave")
        }
    }

    /// A page that never closes (a hung renderer: no question, never gone) does not keep its tab out for good: after
    /// `PageClosingTabs.limit` the tab is back at its place with the same page.
    @Test func aHiddenPageThatSaysNothingHasItsTabBackAfterTheLimit() async throws {
        try await PinnedPageTests.withApp { services, connection in
            let store = services.daemon.store
            let pane = try #require(services.windows.active?.focusedPane)
            let handle = pane.pane.handle
            let silent = try await connection.newFrontendBrowserTab(url: "https://example.com/hung", engine: .webkit, in: handle, activate: true)
            try await PinnedPageTests.until({ store.tab(surface: silent.surface).map { pane.orderedIDs.map(\.rawValue).contains($0.id) } == true })
            let id = try #require(store.tab(surface: silent.surface)).id
            pane.select(StripTabID(id))
            try await PinnedPageTests.until({ services.cache.browsers[id] != nil }, report: { "the page of \(id) was never made" })
            let page = try #require(services.cache.browsers[id]?.tab)
            let order = pane.orderedIDs
            let undo = try #require(services.closedTabs?.undoToasts)
            undo.pageDecidesClose = { _, tab in tab.rawValue == id }
            undo.pageClosing.canAsk = { _ in false }
            let clock = ManualClock()
            undo.pageClosing.clock = clock

            #expect(services.registry.perform("closeTab", invocation: ActionInvocation(target: ActionTargetRef(kind: .tab, id: id), origin: .user)))
            #expect(!pane.orderedIDs.map(\.rawValue).contains(id))
            try await clock.waitForSleeper()
            clock.advance(by: PageClosingTabs.limit)
            try await PinnedPageTests.until({ pane.orderedIDs == order }, within: .seconds(5), report: { "the silent page's tab never came back: \(pane.orderedIDs) for \(order)" })
            #expect(!undo.pageClosing.hides(id))
            #expect(services.cache.browsers[id]?.tab === page, "the tab got a new page (reloaded)")
            #expect(store.liveTreeLists(tab: id) == true)
        }
    }

    /// A pane whose last tab is a page that cannot ask leaves its window in the press's turn, its tab still the
    /// daemon's; the page's close then closes the pane for the daemon, and the pane never shows again on the way.
    ///
    /// The count: the page is asked to close 0 times in the press's turn, while the pane still shows it under the
    /// neighbours that move into its room, and once when the pane is gone (2026-12-08: asked in the press's turn, the
    /// page closed a few frames before its pane left, which showed its page area emptied for a frame).
    @Test func aPaneWhoseLastTabIsSuchAPageLeavesInThePresssTurn() async throws {
        try await PinnedPageTests.withApp { services, connection in
            let (controller, id, page, screenPanes) = try await Self.splitPaneWithOnePage(services, connection)
            let store = services.daemon.store
            let layout = try #require(controller.workspace?.layoutModel)
            let undo = try #require(services.closedTabs?.undoToasts)
            var deciding: Set<String> = [id], asked = 0
            undo.pageDecidesClose = { _, tab in asked += 1; return deciding.contains(tab.rawValue) }
            undo.pageClosing.canAsk = { _ in false }

            #expect(services.registry.perform("closeTab", invocation: ActionInvocation(target: ActionTargetRef(kind: .tab, id: id), origin: .user)))
            #expect(layout.isClosing(controller.layoutPaneID), "the pane stayed on screen for its page's round trip")
            #expect(controller.orderedIDs.isEmpty, "the tab stayed in its strip: \(controller.orderedIDs)")
            #expect(store.liveTreeLists(tab: id) == true, "the tab was closed before its page closed")
            #expect(screenPanes().count == 2, "the pane was closed for the daemon before its page closed")
            #expect(asked == 0, "the page was asked to close in the press's turn, while its pane still showed it")
            #expect(undo.pageClosing.waitsForPane(id), "the page does not wait for its pane to go")
            #expect(services.cache.browsers[id]?.tab === page, "the page was let go before its pane left")

            try await PinnedPageTests.until({ asked == 1 }, within: .seconds(10), report: { "asked \(asked) times once the pane was gone" })
            #expect(undo.pageClosing.hides(id))
            #expect(!undo.pageClosing.waitsForPane(id))
            #expect(store.liveTreeLists(tab: id) == true, "the tab was closed before its page closed")
            #expect(layout.isClosing(controller.layoutPaneID), "asking the page showed its pane again")

            deciding.remove(id)
            services.cache.pageRequests.browserTab(page, didRequest: .close)
            #expect(layout.isClosing(controller.layoutPaneID), "the page's close showed its pane again")
            try await PinnedPageTests.until({ screenPanes().count == 1 }, within: .seconds(10),
                                            report: { "the page's close left \(screenPanes().count) panes" })
            #expect(store.liveTreeLists(tab: id) == false)
            #expect(asked == 1, "the page was asked \(asked) times")
        }
    }

    /// A page with nothing to decide (no document yet: a blank New Tab; a renderer that ended) as its pane's last tab:
    /// the pane leaves in the press's turn, and the tab's close, which lets the page go, follows once the pane is gone,
    /// never while the pane still shows the page.
    @Test func aPaneWhoseLastTabsPageDecidesNothingClosesOnceThePaneIsGone() async throws {
        try await PinnedPageTests.withApp { services, connection in
            let (controller, id, page, screenPanes) = try await Self.splitPaneWithOnePage(services, connection)
            let store = services.daemon.store
            let layout = try #require(controller.workspace?.layoutModel)
            let undo = try #require(services.closedTabs?.undoToasts)
            var asked = 0
            undo.pageDecidesClose = { _, _ in asked += 1; return false }
            undo.pageClosing.canAsk = { _ in false }

            #expect(services.registry.perform("closeTab", invocation: ActionInvocation(target: ActionTargetRef(kind: .tab, id: id), origin: .user)))
            #expect(layout.isClosing(controller.layoutPaneID), "the pane stayed on screen")
            #expect(asked == 0, "the tab's close began in the press's turn, while its pane still showed its page")
            #expect(store.liveTreeLists(tab: id) == true)
            #expect(services.cache.browsers[id]?.tab === page, "the page was let go before its pane left")

            try await PinnedPageTests.until({ screenPanes().count == 1 }, within: .seconds(10),
                                            report: { "\(screenPanes().count) panes, asked \(asked) times" })
            #expect(asked == 1, "the page was asked \(asked) times")
            #expect(store.liveTreeLists(tab: id) == false)
            #expect(!undo.pageClosing.hides(id) && !undo.pageClosing.waitsForPane(id))
        }
    }

    /// The last tab's page asks after all: its pane is back on screen with the tab, selected, before the question.
    @Test func aPaneWhoseLastTabsPageAsksAfterAllIsBackWithItsTab() async throws {
        try await PinnedPageTests.withApp { services, connection in
            let (controller, id, page, screenPanes) = try await Self.splitPaneWithOnePage(services, connection)
            let store = services.daemon.store
            let layout = try #require(controller.workspace?.layoutModel)
            let undo = try #require(services.closedTabs?.undoToasts)
            undo.pageDecidesClose = { _, tab in tab.rawValue == id }
            undo.pageClosing.canAsk = { _ in false }

            #expect(services.registry.perform("closeTab", invocation: ActionInvocation(target: ActionTargetRef(kind: .tab, id: id), origin: .user)))
            #expect(layout.isClosing(controller.layoutPaneID), "the pane stayed on screen for its page's round trip")
            // The page is asked once its pane is gone (`askOncePaneIsGone`), and can ask its question only after that.
            try await PinnedPageTests.until({ undo.pageClosing.hides(id) }, within: .seconds(10), report: { "the page was never asked to close" })

            services.cache.pageRequests.browserTab(page, didRequest: .activate)
            #expect(!layout.isClosing(controller.layoutPaneID), "the asking page's pane is not back on screen")
            // The pane that shows the tab now: the one that left when its close was committed is not shown again.
            let shown = try #require(services.paneController(for: controller.pane), "no pane shows the asking tab")
            #expect(shown.orderedIDs.map(\.rawValue) == [id], "the asking tab is not back in its strip: \(shown.orderedIDs)")
            #expect(shown.stripModel.selectedID?.rawValue == id)
            #expect(services.cache.browsers[id]?.tab === page, "the tab got a new page (reloaded)")
            #expect(store.liveTreeLists(tab: id) == true)
            #expect(screenPanes().count == 2)
        }
    }

    /// A second pane, split to the right, whose only tab is a browser page: its controller, the tab, its page, and the
    /// screen's panes as the daemon has them.
    private static func splitPaneWithOnePage(_ services: AppServices, _ connection: DaemonConnection) async throws
        -> (PaneController, String, any BrowserTab, () -> [PaneModel]) {
        let store = services.daemon.store
        let window = try #require(services.windows.active)
        let first = try #require(window.workspaceContent?.panes.values.first?.pane)
        _ = try await connection.split(first.handle, direction: .right)
        let screenPanes = { store.workspaces.flatMap(\.screens).first { $0.panes.contains { $0 === first } }?.panes ?? [] }
        try await PinnedPageTests.until({ screenPanes().count == 2 && screenPanes().allSatisfy { !$0.tabs.isEmpty } && window.workspaceContent?.panes.count == 2 },
                                        within: .seconds(30), report: { "\(screenPanes().count) panes" })
        let right = try #require(screenPanes().first { $0 !== first })
        let created = try await connection.newFrontendBrowserTab(url: "https://example.com/right", engine: .webkit, in: right.handle, activate: true)
        try await PinnedPageTests.until({ store.tab(surface: created.surface) != nil })
        let id = try #require(store.tab(surface: created.surface)).id
        // The right pane keeps only the page: its terminal closes as a script closes it (no question).
        for tab in right.tabs where tab.id != id {
            #expect(services.registry.perform("closeTab", invocation: ActionInvocation(target: ActionTargetRef(kind: .tab, id: tab.id), origin: .cli)))
        }
        let controller = try #require(services.paneController(for: right))
        try await PinnedPageTests.until({ controller.orderedIDs.map(\.rawValue) == [id] }, report: { "\(controller.orderedIDs)" })
        try await PinnedPageTests.until({ services.cache.browsers[id] != nil }, report: { "the page of \(id) was never made" })
        let page = try #require(services.cache.browsers[id]?.tab)
        return (controller, id, page, screenPanes)
    }
}
