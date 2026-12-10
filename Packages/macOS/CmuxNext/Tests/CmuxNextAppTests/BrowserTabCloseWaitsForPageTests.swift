import AppKit
@testable import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextDaemon
import CmuxNextDaemonService
import Foundation
import Testing

/// Leo 2026-12-04: "closing tabs is really slow for some reason. it's like... waiting for a tab to load then closing
/// instead of just closing it?" A person's close of a live Chromium tab whose page runs beforeunload
/// (`BrowserUserClosing`) takes the tab out of its strip in the close's own turn and shows its neighbour; the page
/// decides in the background (`PageCloseHides`). Its own close (no handler, or Leave) closes the tab then; a page that
/// asks brings its tab back at its place, selected, with the same page (User 2026-11-12: never a new page); a page
/// silent past the limit closes without asking. A pane whose last tab is a deciding page leaves immediately too. The page
/// that decides is the injected `pageDecidesClose`; its own close is the `.close` request BrowserPageRequests gets (as
/// `CEFTab.browserDidClose` sends it), its question the `.activate` `CEFTab.beforeUnloadAsked` sends. Through the app
/// against a same-tree daemon.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct BrowserTabCloseWaitsForPageTests {
    /// Tabs `names` (browser pages) in the focused pane, the last selected, each page made; returns the pane, ids and pages.
    private func pagesInFocusedPane(_ services: AppServices, _ connection: DaemonConnection,
                                    _ names: [String]) async throws -> (PaneController, [String], [any BrowserTab]) {
        let store = services.daemon.store
        let pane = try #require(services.windows.active?.focusedPane)
        var ids: [String] = []
        for name in names {
            let surface = try await connection.newFrontendBrowserTab(url: "https://example.com/\(name)", engine: .webkit,
                                                                    in: pane.pane.handle, activate: true).surface
            try await PinnedPageTests.until({ store.tab(surface: surface).map { pane.orderedIDs.map(\.rawValue).contains($0.id) } == true })
            ids.append(try #require(store.tab(surface: surface)).id)
        }
        var pages: [any BrowserTab] = []
        for id in ids {
            pane.select(StripTabID(id))
            try await PinnedPageTests.until({ services.cache.browsers[id] != nil }, report: { "the page of \(id) was never made" })
            pages.append(try #require(services.cache.browsers[id]?.tab))
        }
        return (pane, ids, pages)
    }

    /// Cmd-W on a deciding page's tab: the tab leaves its strip and its neighbour shows in the close's own turn, never
    /// after the page answers; the page's own close then closes the tab. The timing test of the 2026-12-04 report.
    @Test func aDecidingPagesTabLeavesAtOnceAndItsNeighbourShows() async throws {
        try await PinnedPageTests.withApp { services, connection in
            let store = services.daemon.store
            let (pane, ids, pages) = try await pagesInFocusedPane(services, connection, ["kept", "form"])
            let (kept, id, page) = (ids[0], ids[1], pages[1])
            let undo = try #require(services.closedTabs?.undoToasts)
            var deciding: Set<String> = [id]
            undo.pageDecidesClose = { _, tab in deciding.contains(tab.rawValue) }

            let start = ContinuousClock.now
            #expect(services.registry.perform("closeTab", invocation: ActionInvocation(target: ActionTargetRef(kind: .tab, id: id), origin: .user)))
            let took = ContinuousClock.now - start
            // Same turn: no await between the close and these reads, so nothing the page or the daemon answers can count.
            #expect(!pane.orderedIDs.map(\.rawValue).contains(id), "the close waited for its page: \(pane.orderedIDs) after \(took)")
            #expect(pane.stripModel.selectedID?.rawValue == kept, "the neighbour did not show at once: \(String(describing: pane.stripModel.selectedID))")
            #expect(took < .milliseconds(100), "the close took \(took) on the main actor")
            #expect(store.liveTreeLists(tab: id) == true, "the tab closed before its page decided")

            // The page closes (no handler, or Leave): its tab closes then.
            deciding.remove(id)
            services.cache.pageRequests.browserTab(page, didRequest: .close)
            #expect(!pane.orderedIDs.map(\.rawValue).contains(id), "the page's close showed its tab again")
            try await PinnedPageTests.until({ store.liveTreeLists(tab: id) == false }, within: .seconds(4),
                                            report: { "the page's close did not close its tab: \(pane.orderedIDs)" })
            #expect(store.tab(id: kept) != nil, "the other tab closed")
        }
    }

    /// Cmd-W, Cmd-W: the second close, on the neighbour the first one showed (its page deciding too, as a page still
    /// loading does), also takes effect at once; neither waits for the other's page.
    @Test func aQuickSecondCloseNeverWaitsForTheNextTabsPage() async throws {
        try await PinnedPageTests.withApp { services, connection in
            let store = services.daemon.store
            let (pane, ids, pages) = try await pagesInFocusedPane(services, connection, ["kept", "loading", "first"])
            let (kept, next, first) = (ids[0], ids[1], ids[2])
            let undo = try #require(services.closedTabs?.undoToasts)
            var deciding: Set<String> = [next, first]
            undo.pageDecidesClose = { _, tab in deciding.contains(tab.rawValue) }

            let close = { () -> Bool in
                guard let selected = pane.stripModel.selectedID else { return false }
                return services.registry.perform("closeTab", invocation: ActionInvocation(target: ActionTargetRef(kind: .tab, id: selected.rawValue), origin: .user))
            }
            #expect(close())
            #expect(pane.stripModel.selectedID?.rawValue == next, "the first close did not show its neighbour at once")
            #expect(close())
            #expect(!pane.orderedIDs.map(\.rawValue).contains { [next, first].contains($0) }, "the second close waited for a page: \(pane.orderedIDs)")
            #expect(pane.stripModel.selectedID?.rawValue == kept)

            deciding = []
            for page in pages.dropFirst() { services.cache.pageRequests.browserTab(page, didRequest: .close) }
            try await PinnedPageTests.until({ [next, first].allSatisfy { store.liveTreeLists(tab: $0) == false } }, within: .seconds(6),
                                            report: { "open: \(pane.orderedIDs)" })
            #expect(pane.orderedIDs.map(\.rawValue).contains(kept))
        }
    }

    /// The page asks ("Leave site?") and the person stays: the tab comes back at its place, selected, with the same
    /// page (no new page, no reload), and nothing closes it later without asking.
    @Test func aPageThatAsksBringsItsTabBackWithTheSamePage() async throws {
        try await PinnedPageTests.withApp { services, connection in
            let store = services.daemon.store
            let (pane, ids, pages) = try await pagesInFocusedPane(services, connection, ["kept", "form"])
            let (id, page) = (ids[1], pages[1])
            let order = pane.orderedIDs
            let undo = try #require(services.closedTabs?.undoToasts)
            undo.pageHides.limit = .seconds(1)
            undo.pageDecidesClose = { _, tab in tab.rawValue == id }

            #expect(services.registry.perform("closeTab", invocation: ActionInvocation(target: ActionTargetRef(kind: .tab, id: id), origin: .user)))
            #expect(!pane.orderedIDs.map(\.rawValue).contains(id), "the close waited for its page")
            // The page asks: as `CEFTab.beforeUnloadAsked`, it asks to come forward.
            services.cache.pageRequests.browserTab(page, didRequest: .activate)
            #expect(pane.orderedIDs == order, "the asking tab did not come back at its place: \(pane.orderedIDs)")
            #expect(pane.stripModel.selectedID?.rawValue == id, "the asking tab is not selected")
            // The person stays: watch past the silent-page limit.
            var left = false
            let until = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < until {
                if pane.orderedIDs != order || pane.stripModel.selectedID?.rawValue != id { left = true }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(!left, "the asking tab left its strip or its selection")
            #expect(services.cache.browsers[id]?.tab === page, "the tab got a new page (reloaded)")
            #expect(store.liveTreeLists(tab: id) == true, "a page that asks was closed without the person's Leave")
        }
    }

    /// A page that never answers (a hung renderer) never keeps its tab: past the limit it closes without asking.
    @Test func aSilentPageClosesItsTabPastTheLimit() async throws {
        try await PinnedPageTests.withApp { services, connection in
            let store = services.daemon.store
            let (pane, ids, _) = try await pagesInFocusedPane(services, connection, ["kept", "hung"])
            let id = ids[1]
            let undo = try #require(services.closedTabs?.undoToasts)
            undo.pageHides.limit = .milliseconds(300)
            var decisionCount = 0
            undo.pageDecidesClose = { _, tab in
                if tab.rawValue == id { decisionCount += 1; return true }
                return false
            }

            #expect(services.registry.perform("closeTab", invocation: ActionInvocation(target: ActionTargetRef(kind: .tab, id: id), origin: .user)))
            #expect(!pane.orderedIDs.map(\.rawValue).contains(id))
            try await PinnedPageTests.until({ store.liveTreeLists(tab: id) == false }, within: .seconds(5),
                                            report: { "the silent page's tab never closed: \(pane.orderedIDs)" })
            #expect(!pane.orderedIDs.map(\.rawValue).contains(id), "the silent page's tab came back")
            try await Task.sleep(for: .milliseconds(700))
            #expect(decisionCount == 1, "the timeout re-entered the page-close path \(decisionCount) times")
        }
    }

    enum FinalPageDecision: CaseIterable, Sendable { case close, ask, silent }

    /// A final deciding tab hides its pane immediately; a question restores the same page and focus, and either
    /// the page's close or its silence deadline completes the pending pane close.
    @Test(arguments: FinalPageDecision.allCases)
    func aPaneWhoseLastTabIsADecidingPageLeavesAtOnce(decision: FinalPageDecision) async throws {
        try await PinnedPageTests.withApp { services, connection in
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
            let layout = try #require(controller.workspace?.layoutModel)
            let undo = try #require(services.closedTabs?.undoToasts)
            var deciding: Set<String> = [id]
            undo.pageDecidesClose = { _, tab in deciding.contains(tab.rawValue) }
            undo.pageHides.limit = decision == .silent ? .milliseconds(300) : .seconds(5)
            PaneHandlers.focus(controller.layoutPaneID, in: try #require(controller.workspace))

            #expect(services.registry.perform("closeTab", invocation: ActionInvocation(target: ActionTargetRef(kind: .tab, id: id), origin: .user)))
            #expect(layout.isClosing(controller.layoutPaneID), "the final tab's pane waited for its page")
            #expect(controller.orderedIDs.isEmpty, "the deciding tab stayed in its strip: \(controller.orderedIDs)")
            #expect(store.liveTreeLists(tab: id) == true, "hiding the pane closed the page before its decision")

            if decision == .ask {
                services.cache.pageRequests.browserTab(page, didRequest: .activate)
                #expect(!layout.isClosing(controller.layoutPaneID), "the asking page's pane stayed hidden")
                #expect(controller.orderedIDs.map(\.rawValue) == [id])
                #expect(controller.stripModel.selectedID?.rawValue == id)
                #expect(controller.isFocusedInWorkspace, "the asking page did not regain focus")
                #expect(services.cache.browsers[id]?.tab === page, "restoring the pane reloaded its page")
                #expect(services.registry.perform("closeTab", invocation: ActionInvocation(target: ActionTargetRef(kind: .tab, id: id), origin: .user)))
                #expect(layout.isClosing(controller.layoutPaneID) && controller.orderedIDs.isEmpty)
            }
            if decision != .silent {
                deciding.remove(id)
                services.cache.pageRequests.browserTab(page, didRequest: .close)
            }
            try await PinnedPageTests.until({ screenPanes().count == 1 }, within: .seconds(10),
                                            report: { "the page's close left \(screenPanes().count) panes" })
            #expect(store.liveTreeLists(tab: id) == false)
        }
    }

    /// Both tabs of a split pane are deciding pages, closed in one gesture: they hide while their pages close (their
    /// `.close` requests), and the gesture is still ONE Reopen Closed step (Lawrence 2026-10-23).
    @Test func closingAPanesDecidingPagesIsOneReopenStep() async throws {
        try await PinnedPageTests.withApp { services, connection in
            let store = services.daemon.store
            let window = try #require(services.windows.active)
            let first = try #require(window.workspaceContent?.panes.values.first?.pane)
            _ = try await connection.split(first.handle, direction: .right)
            let screenPanes = { store.workspaces.flatMap(\.screens).first { $0.panes.contains { $0 === first } }?.panes ?? [] }
            try await PinnedPageTests.until({ screenPanes().count == 2 && screenPanes().allSatisfy { !$0.tabs.isEmpty } && window.workspaceContent?.panes.count == 2 },
                                            within: .seconds(30), report: { "\(screenPanes().count) panes" })
            let right = try #require(screenPanes().first { $0 !== first })
            let urls = ["https://example.com/closing-pane-a", "https://example.com/closing-pane-b"]
            let expectedURLs = Set(urls)
            var ids: [String] = []
            for url in urls {
                let page = try await connection.newFrontendBrowserTab(url: url, engine: .webkit, in: right.handle, activate: true)
                try await PinnedPageTests.until({ store.tab(surface: page.surface) != nil })
                ids.append(try #require(store.tab(surface: page.surface)).id)
            }
            for tab in right.tabs where !ids.contains(tab.id) {
                #expect(services.registry.perform("closeTab", invocation: ActionInvocation(target: ActionTargetRef(kind: .tab, id: tab.id), origin: .cli)))
            }
            let controller = try #require(services.paneController(for: right))
            try await PinnedPageTests.until({ Set(controller.orderedIDs.map(\.rawValue)) == Set(ids) }, report: { "\(controller.orderedIDs)" })
            var pages: [any BrowserTab] = []
            for id in ids {
                controller.select(StripTabID(id))
                try await PinnedPageTests.until({ services.cache.browsers[id] != nil }, report: { "the page of \(id) was never made" })
                pages.append(try #require(services.cache.browsers[id]?.tab))
            }
            let layout = try #require(controller.workspace?.layoutModel)
            let paneID = controller.layoutPaneID
            let undo = try #require(services.closedTabs?.undoToasts)
            var deciding = Set(ids)
            undo.pageDecidesClose = { _, tab in deciding.contains(tab.rawValue) }
            let seen = Set(store.closedItems.map(\.id))

            CloseUndoToasts.close(in: controller, ids.map { StripTabID($0) })
            #expect(layout.isClosing(paneID), "the pane waited for its pages")
            #expect(controller.orderedIDs.isEmpty, "deciding tabs stayed in their strip: \(controller.orderedIDs)")
            // The pages close, one after the other, as Chromium reports them.
            deciding = []
            services.cache.pageRequests.browserTab(pages[0], didRequest: .close)
            #expect(undo.pageDecidedCloses.isWaiting && undo.pageHides.contains(ids[0]), "the first page left the group before the second answered")
            services.cache.pageRequests.browserTab(pages[1], didRequest: .close)
            try await PinnedPageTests.until({ ids.allSatisfy { store.liveTreeLists(tab: $0) == false } }, within: .seconds(10),
                                            report: { "open: \(ids.filter { store.liveTreeLists(tab: $0) != false })" })
            // The setup terminal's history record can arrive independently of the browser close.
            let fresh = { store.closedItems.filter { !seen.contains($0.id) }.map(\.tabs) }
            let matching = { fresh().filter { !expectedURLs.isDisjoint(with: $0.compactMap(\.url)) } }
            try await PinnedPageTests.until({ expectedURLs.isSubset(of: matching().flatMap { $0.compactMap(\.url) }) },
                                            report: { "closed: \(fresh().map { $0.map(\.url) })" })
            let groups = matching()
            try #require(groups.count == 1, "one gesture stored multiple Reopen Closed steps: \(groups.map { $0.map(\.url) })")
            #expect(groups[0].count == 2 && Set(groups[0].compactMap(\.url)) == expectedURLs)
        }
    }
}
