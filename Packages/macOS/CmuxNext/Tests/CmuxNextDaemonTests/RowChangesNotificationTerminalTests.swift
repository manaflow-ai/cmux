import CmuxNextCompat
import Foundation
import Testing
@testable import CmuxNextDaemon

/// A notification's text names the workspaces that hold a tab on its surface, and a terminal shown in two workspaces
/// names both (`WorkspaceRowChanges`); the store's row lookups answer by pane and by terminal from its index.
@MainActor
struct RowChangesNotificationTerminalTests {
    private static func notification(_ id: UInt64, surface: SurfaceID, body: String) throws -> DaemonNotification {
        let json = #"{"notification":\#(id),"title":"","body":"\#(body)","level":"info","surface":\#(surface.rawValue)}"#
        return try JSONDecoder().decode(DaemonNotification.self, from: Data(json.utf8))
    }

    private static func ledger(_ entries: [(surface: SurfaceID, body: String, acknowledged: Bool)]) throws -> [ListNotificationsRequest.Entry] {
        try entries.enumerated().map { index, entry in
            let json = #"{"id":"n\#(index)","title":"","body":"\#(entry.body)","level":"info","surface":\#(entry.surface.rawValue),"#
                + #""created_at_ms":\#(1000 - index),"acknowledged":\#(entry.acknowledged)}"#
            return try JSONDecoder().decode(ListNotificationsRequest.Entry.self, from: Data(json.utf8))
        }
    }

    /// A store whose tab on `surface` of workspace 2 has notification `id` unread.
    private static func store(_ reports: RowReports, unread id: UInt64) -> DaemonStore {
        let store = RowTree.store(reports)
        store.apply(snapshot: RowTree.tree(changing: 2) {
            $0.screens[0].panes[0].tabs[0].notification = TabNotification(notification: NotificationID(rawValue: id), unread: true)
        })
        return store
    }

    // MARK: Notification texts

    @Test func aNotificationsTextNamesItsSurfacesWorkspace() throws {
        let reports = RowReports(), store = Self.store(reports, unread: 7)
        let surface = RowTree.surface(2, 0), tab = try #require(store.tab(surface: surface))
        let event = DaemonEvent.notification(try Self.notification(7, surface: surface, body: "Tests pass"))
        reports.expectWrite(names: ["w2"], "a notification's text") { _ = store.apply(event) }
        #expect(store.notificationText(for: tab) == "Tests pass")
    }

    @Test func theLedgersSeedNamesOnlyTheSurfacesWhoseTextChanged() throws {
        let reports = RowReports(), store = Self.store(reports, unread: 7)
        let first = try Self.ledger([(RowTree.surface(1, 0), "one", false), (RowTree.surface(2, 0), "two", false), (RowTree.surface(3, 0), "read", true)])
        reports.expectWrite(names: ["w1", "w2"], "a ledger of two unread texts") { store.seedNotificationTexts(first) }
        #expect(store.notificationText(for: try #require(store.tab(surface: RowTree.surface(2, 0)))) == "two")
        // One text changes, one goes, one comes: each names its own workspace, the one that stays names nothing.
        let second = try Self.ledger([(RowTree.surface(1, 0), "one", false), (RowTree.surface(3, 1), "three", false)])
        reports.expectWrite(names: ["w2", "w3"], "a ledger without one text and with another") { store.seedNotificationTexts(second) }
    }

    @Test func aNewNotificationReplacesItsSurfacesLedgerText() throws {
        let reports = RowReports(), store = Self.store(reports, unread: 9)
        let surface = RowTree.surface(2, 0), tab = try #require(store.tab(surface: surface))
        store.seedNotificationTexts(try Self.ledger([(surface, "old", false)]))
        // A blank notification has no text of its own, and still drops the ledger's.
        let blank = DaemonEvent.notification(try Self.notification(8, surface: surface, body: " "))
        reports.expectWrite(names: ["w2"], "a blank notification over a ledger text") { _ = store.apply(blank) }
        #expect(store.notificationText(for: tab) == nil)
    }

    @Test func aTextDroppedPastTheLimitNamesItsOwnSurface() throws {
        let reports = RowReports(), store = RowTree.store(reports)
        _ = store.apply(.notification(try Self.notification(1, surface: RowTree.surface(1, 0), body: "oldest")))
        for id in 2...UInt64(NotificationTexts.limit) {
            _ = store.apply(.notification(try Self.notification(id, surface: RowTree.surface(2, 0), body: "text \(id)")))
        }
        // One more: the oldest text (workspace 1's) is dropped, and the new one is workspace 3's.
        let newest = DaemonEvent.notification(try Self.notification(UInt64(NotificationTexts.limit) + 1, surface: RowTree.surface(3, 0), body: "newest"))
        let over = reports.during { _ = store.apply(newest) }
        #expect(over == [["w1", "w3"]], "the notification past the limit reported \(over)")
    }

    // MARK: A terminal shown in two workspaces

    /// ``RowTree/tree(_:)`` whose workspaces 1 and 3 each hold a tab (its own surface) on terminal `term_shared`.
    private static func sharedTree() -> DaemonTree {
        var tree = RowTree.tree()
        for w in [1, 3] { tree.workspaces[w - 1].screens[0].panes[0].tabs[1].terminalResourceID = ResourceID(rawValue: "term_shared") }
        return tree
    }

    @Test func theLookupsAnswerByTerminalAndByPane() {
        let reports = RowReports(), store = RowTree.store(reports)
        store.apply(snapshot: Self.sharedTree())
        let lookups = DaemonRowWorkspaces(store)
        #expect(lookups.ids(viewingTerminal: "term_shared").sorted() == ["w1", "w3"])
        #expect(lookups.ids(viewingTerminal: "term_2_0") == ["w2"])
        #expect(lookups.ids(viewingTerminal: "term_none").isEmpty)
        let pane = store.pane(RowTree.pane(2))
        #expect(lookups.ids(holdingPane: pane?.id ?? "") == ["w2"], "by the pane's public id")
        #expect(lookups.ids(holdingPane: "pane_3") == ["w3"], "by the pane's resource id")
        #expect(lookups.ids(holdingPane: "pane_none").isEmpty)
        #expect(lookups.ids(holdingTab: "tab_1_1") == ["w1"])
        #expect(lookups.ids(holdingSurface: RowTree.surface(3, 1).rawValue) == ["w3"])
    }

    @Test func aSharedTerminalsAgentNamesBothWorkspaces() {
        let reports = RowReports(), store = RowTree.store(reports)
        store.apply(snapshot: Self.sharedTree())
        // The event names one view's surface and the terminal: every view shows the agent.
        let status = AgentStatus(surface: RowTree.surface(1, 1), terminalID: ResourceID(rawValue: "term_shared"), state: .done, agent: "claude", updatedAtMs: 4)
        reports.expectWrite(names: ["w1", "w3"], "an agent of a terminal two workspaces show") { _ = store.apply(.agentChanged(status)) }
        #expect(store.tab(surface: RowTree.surface(3, 1))?.agent == status)
    }

    @Test func aSharedTerminalsStateNamesBothWorkspaces() {
        let reports = RowReports(), store = RowTree.store(reports)
        store.apply(snapshot: Self.sharedTree())
        store.apply(.sessionState(.snapshot(SessionStateMirror())))
        let terminal = ResourceID(rawValue: "term_shared")
        reports.expectWrite(names: ["w1", "w3"], "a command of a terminal two workspaces show") {
            store.apply(.sessionState(.delta([.terminal(terminal, nil, busySinceMs: 70)])))
        }
        #expect(store.tab(surface: RowTree.surface(1, 1))?.commandSinceMs == 70)
        #expect(store.tab(surface: RowTree.surface(3, 1))?.commandSinceMs == 70, "the second view did not take the terminal's state")
    }
}
