import Foundation
import Testing
@testable import CmuxNextDaemon

/// A new browser tab's stand-in (PL-cef-tab, `PaneBrowserTabOpener.openStandIn`): `new-frontend-browser-tab`
/// takes no transaction, so the daemon's raw `tab-added` can arrive before the reply with nothing
/// naming its create. Shown as it came, the pane listed the daemon's tab BESIDE the stand-in until
/// the reply (two new tabs for one key). It stays hidden, the stand-in showing, until the reply
/// names it; then it takes the stand-in's place in one apply.
@MainActor
struct BrowserStandInIntentTests {
    private static let pane = PaneID(rawValue: 3)
    private static let baseKey = WorkspaceKey(rawValue: "00000000-0000-4000-8000-000000000001")
    private static let base = WorkspaceSnapshot(
        id: WorkspaceHandle(rawValue: 1), key: baseKey, name: "1",
        screens: [ScreenSnapshot(id: ScreenID(rawValue: 2), active: true, activePane: pane, layout: .leaf(pane),
                                 panes: [PaneSnapshot(id: pane, tabs: [TabSnapshot(surface: SurfaceID(rawValue: 4))])])])

    private static func store() -> DaemonStore {
        let store = DaemonStore()
        store.apply(snapshot: DaemonTree(workspaceRevision: 1, workspaces: [base]))
        return store
    }

    private static func tabs(_ store: DaemonStore) throws -> [SurfaceID] {
        try #require(store.workspace(id: baseKey.rawValue)?.screens.first?.panes.first).tabs.map(\.surface)
    }

    /// The stand-in's record, as `ProvisionalTab.browser(url:engine:profile:)` makes it.
    private static func standIn(_ provisional: ProvisionalTab, engine: String) -> TabSnapshot {
        TabSnapshot(surface: provisional.surface, tabResourceID: ResourceID(rawValue: provisional.id), kind: .browser,
                    url: "https://example.com/", browserRenderer: "frontend", browserEngine: engine)
    }

    private static func browserAdded(_ surface: SurfaceID, engine: String, sequence: UInt64) -> DaemonEventEnvelope {
        let entity = TabSnapshot(surface: surface, tabResourceID: ResourceID(rawValue: "tab_\(surface.rawValue)"), kind: .browser,
                                 url: "https://example.com/", browserRenderer: "frontend", browserEngine: engine)
        return DaemonEventEnvelope(sequence: sequence, event: .tabAdded(TabDelta(
            workspace: WorkspaceHandle(rawValue: 1), screen: ScreenID(rawValue: 2), pane: pane, surface: surface,
            index: 1, entity: entity, clientTransactionID: nil)))
    }

    @Test func standInShowsInItsPaneInTheIntentsTurn() throws {
        let store = Self.store()
        let provisional = ProvisionalTab()
        store.intend(.createTab(pane: Self.pane, provisional: Self.standIn(provisional, engine: "cef")), transaction: .generate())
        #expect(try Self.tabs(store) == [SurfaceID(rawValue: 4), provisional.surface])
    }

    @Test func daemonBrowserTabWaitsHiddenForTheReplyThenTakesTheStandInsPlace() throws {
        let store = Self.store()
        let provisional = ProvisionalTab(), transaction = ClientTransactionID.generate()
        store.intend(.createTab(pane: Self.pane, provisional: Self.standIn(provisional, engine: "cef")), transaction: transaction)
        _ = store.apply(batch: [Self.browserAdded(SurfaceID(rawValue: 7), engine: "cef", sequence: 1)])
        #expect(try Self.tabs(store) == [SurfaceID(rawValue: 4), provisional.surface], "one new tab: the stand-in, the daemon's hidden")
        ProvisionalTab.created(transaction, surface: SurfaceID(rawValue: 7), in: store)
        #expect(try Self.tabs(store) == [SurfaceID(rawValue: 4), SurfaceID(rawValue: 7)], "the daemon's tab in the stand-in's place")
        store.noteSettled(transaction, at: 1)
        #expect(try Self.tabs(store) == [SurfaceID(rawValue: 4), SurfaceID(rawValue: 7)])
        #expect(store.mirrorViolations.isEmpty)
    }

    /// A browser tab of the other engine (a script's `tab new-webkit` racing the key) is not the stand-in's.
    @Test func anotherEnginesBrowserTabShowsBesideTheStandIn() throws {
        let store = Self.store()
        let provisional = ProvisionalTab()
        store.intend(.createTab(pane: Self.pane, provisional: Self.standIn(provisional, engine: "cef")), transaction: .generate())
        _ = store.apply(batch: [Self.browserAdded(SurfaceID(rawValue: 7), engine: "webkit", sequence: 1)])
        #expect(Set(try Self.tabs(store)) == [SurfaceID(rawValue: 4), SurfaceID(rawValue: 7), provisional.surface])
    }

    @Test func refusedStandInLeavesNothing() throws {
        let store = Self.store()
        let transaction = ClientTransactionID.generate()
        store.intend(.createTab(pane: Self.pane, provisional: Self.standIn(ProvisionalTab(), engine: "webkit")), transaction: transaction)
        store.rejectIntent(transaction)
        #expect(try Self.tabs(store) == [SurfaceID(rawValue: 4)])
        #expect(store.mirrorViolations.isEmpty)
    }

    private static func store(tabs: [TabSnapshot]) -> DaemonStore {
        let store = DaemonStore()
        let ws = WorkspaceSnapshot(
            id: WorkspaceHandle(rawValue: 1), key: baseKey, name: "1",
            screens: [ScreenSnapshot(id: ScreenID(rawValue: 2), active: true, activePane: pane,
                                     layout: .leaf(pane), panes: [PaneSnapshot(id: pane, tabs: tabs)])])
        store.apply(snapshot: DaemonTree(workspaceRevision: 1, workspaces: [ws]))
        return store
    }

    private static func browserAdded(_ surface: SurfaceID, at index: Int, engine: String, sequence: UInt64) -> DaemonEventEnvelope {
        let entity = TabSnapshot(surface: surface, tabResourceID: ResourceID(rawValue: "tab_\(surface.rawValue)"), kind: .browser,
                                 url: "https://example.com/", browserRenderer: "frontend", browserEngine: engine)
        return DaemonEventEnvelope(sequence: sequence, event: .tabAdded(TabDelta(
            workspace: WorkspaceHandle(rawValue: 1), screen: ScreenID(rawValue: 2), pane: pane, surface: surface,
            index: index, entity: entity, clientTransactionID: nil)))
    }

    @Test func standInWithAfterInsertsRightAfterOpenerAndChainsRapidClicks() throws {
        let a = SurfaceID(rawValue: 4), b = SurfaceID(rawValue: 5)
        let store = Self.store(tabs: [TabSnapshot(surface: a), TabSnapshot(surface: b)])
        let p1 = ProvisionalTab(), tx1 = ClientTransactionID.generate()
        let p2 = ProvisionalTab(), tx2 = ClientTransactionID.generate()
        let p3 = ProvisionalTab(), tx3 = ClientTransactionID.generate()

        store.intend(.createTab(pane: Self.pane, provisional: Self.standIn(p1, engine: "cef"), after: a), transaction: tx1)
        #expect(try Self.tabs(store) == [a, p1.surface, b])
        store.intend(.createTab(pane: Self.pane, provisional: Self.standIn(p2, engine: "cef"), after: p1.surface), transaction: tx2)
        store.intend(.createTab(pane: Self.pane, provisional: Self.standIn(p3, engine: "cef"), after: p2.surface), transaction: tx3)
        #expect(try Self.tabs(store) == [a, p1.surface, p2.surface, p3.surface, b])

        // First daemon tab arrives at index 1 and replaces p1; p2 and p3 stay right after it.
        let d1 = SurfaceID(rawValue: 10)
        _ = store.apply(batch: [Self.browserAdded(d1, at: 1, engine: "cef", sequence: 1)])
        #expect(try Self.tabs(store) == [a, p1.surface, p2.surface, p3.surface, b], "d1 hidden until reply names it")
        ProvisionalTab.created(tx1, surface: d1, in: store)
        #expect(try Self.tabs(store) == [a, d1, p2.surface, p3.surface, b], "p2 walks p1 replacement to stay right after d1")
        store.noteSettled(tx1, at: 1)
        #expect(try Self.tabs(store) == [a, d1, p2.surface, p3.surface, b])

        // Second and third settle in order.
        let d2 = SurfaceID(rawValue: 11), d3 = SurfaceID(rawValue: 12)
        _ = store.apply(batch: [Self.browserAdded(d2, at: 2, engine: "cef", sequence: 2)])
        ProvisionalTab.created(tx2, surface: d2, in: store)
        store.noteSettled(tx2, at: 2)
        #expect(try Self.tabs(store) == [a, d1, d2, p3.surface, b])
        _ = store.apply(batch: [Self.browserAdded(d3, at: 3, engine: "cef", sequence: 3)])
        ProvisionalTab.created(tx3, surface: d3, in: store)
        store.noteSettled(tx3, at: 3)
        #expect(try Self.tabs(store) == [a, d1, d2, d3, b])
        #expect(store.mirrorViolations.isEmpty)
    }

    @Test func cancellingEarlierStandInKeepsSiblingAnchoredAfterOpener() throws {
        let a = SurfaceID(rawValue: 4), b = SurfaceID(rawValue: 5)
        let store = Self.store(tabs: [TabSnapshot(surface: a), TabSnapshot(surface: b)])
        let p1 = ProvisionalTab(), tx1 = ClientTransactionID.generate()
        let p2 = ProvisionalTab(), tx2 = ClientTransactionID.generate()

        store.intend(.createTab(pane: Self.pane, provisional: Self.standIn(p1, engine: "cef"), after: a), transaction: tx1)
        store.intend(.createTab(pane: Self.pane, provisional: Self.standIn(p2, engine: "cef"), after: p1.surface), transaction: tx2)
        #expect(try Self.tabs(store) == [a, p1.surface, p2.surface, b])

        #expect(store.creations.cancel(tab: p1.id))
        #expect(try Self.tabs(store) == [a, p2.surface, b], "p2 walks cancelled p1 back to opener a instead of jumping to the end")
        #expect(store.mirrorViolations.isEmpty)
    }

    @Test func standInAfterGroupedOpenerJoinsGroupAndDoesNotSplitOtherGroups() throws {
        let group = TabGroupID(rawValue: "g1")
        let a = SurfaceID(rawValue: 4), b = SurfaceID(rawValue: 5), c = SurfaceID(rawValue: 6)
        var tabA = TabSnapshot(surface: a); tabA.tabGroup = group
        var tabB = TabSnapshot(surface: b); tabB.tabGroup = group
        let tabC = TabSnapshot(surface: c)
        let store = Self.store(tabs: [tabA, tabB, tabC])
        let p1 = ProvisionalTab()
        store.intend(.createTab(pane: Self.pane, provisional: Self.standIn(p1, engine: "cef"), after: a), transaction: .generate())
        #expect(try Self.tabs(store) == [a, p1.surface, b, c])
        #expect(store.tab(surface: p1.surface)?.tabGroup == group)
        #expect(store.mirrorViolations.isEmpty)
    }

    @Test func browserStandInDefaultsTitleToURLAndUsesExplicitTitleWhenGiven() {
        let p1 = ProvisionalTab()
        let fromURL = p1.browser(url: "https://github.com/manaflow-ai/cmux", engine: "cef", profile: nil)
        #expect(fromURL.title == "https://github.com/manaflow-ai/cmux")
        let p2 = ProvisionalTab()
        let explicit = p2.browser(url: "https://github.com/manaflow-ai/cmux", engine: "cef", profile: nil, title: "cmux PR")
        #expect(explicit.title == "cmux PR")
    }
}
