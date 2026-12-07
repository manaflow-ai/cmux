import CmuxNextCompat
import Foundation
import Testing
@testable import CmuxNextDaemon

/// A daemon store names the workspace whose sidebar row a pane's or a tab's write changed (`WorkspaceRowChanges`):
/// the pane's tab list, focus stamp and default tab, and each tab field a row shows. Each write names exactly its
/// workspace; the same write again names nothing.
@MainActor
struct RowChangesTabTests {
    /// ``RowTree/tree(_:)`` with workspace 2's pane changed by `change`.
    private static func tree(pane change: (inout PaneSnapshot) -> Void) -> DaemonTree {
        RowTree.tree(changing: 2) { change(&$0.screens[0].panes[0]) }
    }

    /// ``RowTree/tree(_:)`` with workspace 2's first tab changed by `change`.
    private static func tree(tab change: (inout TabSnapshot) -> Void) -> DaemonTree {
        tree(pane: { change(&$0.tabs[0]) })
    }

    // MARK: The pane

    @Test func aPanesFocusStampAndDefaultTabNameItsWorkspace() {
        let reports = RowReports(), store = RowTree.store(reports)
        reports.expectSnapshot(Self.tree(pane: { $0.focusedAt = 7 }), in: store, names: ["w2"], "a snapshot with another focus stamp")
        reports.expectSnapshot(Self.tree(pane: { $0.focusedAt = 7; $0.activeTab = 1 }), in: store, names: ["w2"], "a snapshot with another default tab")
    }

    @Test func aPanesTabListNamesItsWorkspace() {
        let reports = RowReports(), store = RowTree.store(reports)
        reports.expectSnapshot(Self.tree(pane: { $0.tabs.append(RowTree.tab(2, 2)) }), in: store, names: ["w2"], "a snapshot with a third tab")
        reports.expectSnapshot(Self.tree(pane: { $0.tabs = [RowTree.tab(2, 2), RowTree.tab(2, 0), RowTree.tab(2, 1)] }), in: store, names: ["w2"],
                               "a snapshot with the tabs in another order (another first tab)")
        reports.expectSnapshot(RowTree.tree(), in: store, names: ["w2"], "a snapshot with the third tab gone")
    }

    @Test func aHeldTabListPublishesItsNetChangeOnce() throws {
        let reports = RowReports(), store = RowTree.store(reports)
        let pane = try #require(store.pane(RowTree.pane(2)))
        let first = try #require(pane.tabs.first)
        // Held (a pending tab creation's lift and restore): a tab taken out and put back reports nothing.
        let roundTrip = reports.during {
            _ = pane.holdTabs()
            let lifted = pane.liftTab(surface: first.surface)
            if let lifted { pane.insertTab(lifted, at: 0) }
            pane.publishHeldTabs()
        }
        #expect(roundTrip.isEmpty, "a held tab list that ends as it began reported \(roundTrip)")
        // The hold ends inside the store's apply, as one report: the list and its first tab both changed.
        let net = reports.during {
            reports.rows.batch {
                _ = pane.holdTabs()
                pane.moveTab(surface: first.surface, to: 1)
                pane.publishHeldTabs()
            }
        }
        #expect(net == [["w2"]], "a held tab list that changed reported \(net)")
    }

    // MARK: The tab's fields

    @Test func eachTabFieldOfASnapshotNamesItsWorkspace() {
        let remote = RemoteTerminalRef(sessionID: "s-other", terminalID: TerminalID(rawValue: "4"), sessionName: "other")
        let changes: [(String, (inout TabSnapshot) -> Void)] = [
            ("name", { $0.name = "build" }),
            ("title", { $0.title = "vim" }),
            ("title activity", { $0.titleActivity = .working }),
            ("dead", { $0.dead = true }),
            ("notification", { $0.notification = TabNotification(notification: NotificationID(rawValue: 3), unread: true) }),
            ("url", { $0.url = "https://example.com/a" }),
            ("cwd", { $0.cwd = "/tmp/work" }),
            ("git branch", { $0.gitBranch = "main" }),
            ("browser profile", { $0.browserProfileID = "profile-b" }),
            ("favicon", { $0.faviconURL = "https://example.com/favicon.ico" }),
            ("kind", { $0.kind = .browser }),
            ("remote", { $0.remote = remote }),
            ("app", { $0.app = AppTabRef(app: "store") }),
            ("conversation", { $0.conversation = ConversationTabRef(page: "settings") }),
            ("terminal", { $0.terminalResourceID = ResourceID(rawValue: "term_other") }),
            // The same tab (its `tab_…` id) on another surface: a restored terminal.
            ("surface", { $0.surface = SurfaceID(rawValue: 777) }),
        ]
        for (field, change) in changes {
            let reports = RowReports(), store = RowTree.store(reports)
            reports.expectSnapshot(Self.tree(tab: change), in: store, names: ["w2"], "a snapshot whose tab has another \(field)")
        }
    }

    @Test func aTabsEventsNameItsWorkspace() throws {
        let reports = RowReports(), store = RowTree.store(reports)
        let surface = RowTree.surface(2, 0)
        reports.expectWrite(names: ["w2"], "a title event") { _ = store.apply(.titleChanged(surface: surface, title: "cargo build", activity: .working)) }
        reports.expectWrite(names: ["w2"], "an agent event") { _ = store.apply(.agentChanged(AgentStatus(surface: surface, state: .done, agent: "claude", updatedAtMs: 5))) }
        reports.expectWrite(names: ["w2"], "a presence event") {
            _ = store.apply(.agentPresenceChanged(AgentPresence(surface: surface, activity: .editing, agent: "claude", path: "/r/a.rs")))
        }
        reports.expectWrite(names: ["w2"], "an exit event") { _ = store.apply(.surfaceExited(surface: surface)) }
        // A resize is no row's: it names nothing.
        let resized = reports.during { _ = store.apply(.surfaceResized(surface: surface, size: CellSize(cols: 91, rows: 33))) }
        #expect(resized.isEmpty, "a resize named \(resized)")
        #expect(store.tab(surface: surface)?.size == CellSize(cols: 91, rows: 33), "fixture: the resize did not reach the record")
    }

    @Test func aTabsOwnMarksNameItsWorkspace() throws {
        let reports = RowReports(), store = RowTree.store(reports)
        store.apply(snapshot: Self.tree(tab: { $0.notification = TabNotification(notification: NotificationID(rawValue: 3), unread: true) }))
        let tab = try #require(store.tab(surface: RowTree.surface(2, 0)))
        reports.expectWrite(names: ["w2"], "Mark Tab Unread, shown before its echo") { tab.expectMarkedUnread(true) }
        // The read hides the notification (the tab's mark) and takes it out of the workspace's count: one row, two reports.
        let read = reports.during { tab.expectNotificationRead() }
        #expect(!read.isEmpty && read.allSatisfy { $0 == ["w2"] }, "a notification read named \(read)")
        let again = reports.during { tab.expectNotificationRead() }
        #expect(again.isEmpty, "the same read again named \(again)")
    }

    @Test func aTerminalsStateNamesItsWorkspace() throws {
        let reports = RowReports(), store = RowTree.store(reports)
        store.apply(.sessionState(.snapshot(SessionStateMirror())))
        let terminal = ResourceID(rawValue: "term_2_1")
        reports.expectWrite(names: ["w2"], "a running command") { store.apply(.sessionState(.delta([.terminal(terminal, nil, busySinceMs: 50)]))) }
        // Only the prompt's and the last output's times move: no row reads them.
        let quiet = reports.during { store.apply(.sessionState(.delta([.terminal(terminal, nil, busySinceMs: 50, promptSinceMs: 9, lastOutputMs: 12)]))) }
        #expect(quiet.isEmpty, "a prompt and output time named \(quiet)")
        #expect(store.tab(surface: RowTree.surface(2, 1))?.lastOutputMs == 12, "fixture: the delta did not reach the record")
    }

    @Test func aTabsOwnWriteAlsoNamesAWorkspaceThatShowsItInPlace() throws {
        let reports = RowReports(), store = RowTree.store(reports)
        // The app's resolver: workspace w3 shows tab_2_0 in place of one of its own.
        reports.rows.resolvers.alsoShowingTab = { $0 == "tab_2_0" ? ["w3"] : [] }
        reports.expectWrite(names: ["w2", "w3"], "a title of a tab another workspace shows") {
            _ = store.apply(.titleChanged(surface: RowTree.surface(2, 0), title: "shared"))
        }
        reports.expectWrite(names: ["w2"], "a title of its neighbour") { _ = store.apply(.titleChanged(surface: RowTree.surface(2, 1), title: "own")) }
        // The pane's own write is no tab's: it names the holder alone.
        reports.expectSnapshot(Self.tree(pane: { $0.tabs[0].title = "shared"; $0.tabs[1].title = "own"; $0.focusedAt = 3 }), in: store, names: ["w2"],
                               "a focus stamp of the pane that holds it")
    }

    @Test func seededAgentsAreOneReport() {
        let reports = RowReports(), store = RowTree.store(reports)
        let agents = [1, 3].map { AgentStatus(surface: RowTree.surface($0, 0), state: .done, agent: "codex", updatedAtMs: 8) }
        reports.expectWrite(names: ["w1", "w3"], "a seed of two agents") { store.apply(agents: agents) }
    }

    @Test func formerLocalHostsNameEveryWorkspaceOnceAndOnlyOnAChange() {
        let reports = RowReports(), store = RowTree.store(reports)
        reports.expectWrite(names: ["w1", "w2", "w3"], "this Mac's former hosts") { store.formerLocalHosts = ["install:old": "install:new"] }
    }
}
