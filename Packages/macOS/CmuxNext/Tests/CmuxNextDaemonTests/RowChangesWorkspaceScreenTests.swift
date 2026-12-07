import CmuxNextCompat
import Foundation
import Testing
@testable import CmuxNextDaemon

/// A daemon store names the workspace whose sidebar row a write changed (`WorkspaceRowChanges`): the workspace's own
/// fields and its screens' shape. Each write names exactly its workspace, in one report per apply; the same write
/// again names nothing; a snapshot equal to what the store shows names nothing.
@MainActor
struct RowChangesWorkspaceScreenTests {
    @Test func eachWorkspaceFieldOfASnapshotNamesItsWorkspace() {
        let changes: [(String, (inout WorkspaceSnapshot) -> Void)] = [
            ("name", { $0.name = "renamed" }),
            ("nameSource", { $0.nameSource = .auto }),
            ("nameRevision", { $0.nameRevision = 4 }),
            ("color", { $0.color = "blue" }),
            ("icon", { $0.icon = "star" }),
            ("title", { $0.title = "A title" }),
            ("markedUnread", { $0.markedUnread = true }),
            ("kind", { $0.kind = "task" }),
        ]
        for (field, change) in changes {
            let reports = RowReports(), store = RowTree.store(reports)
            reports.expectSnapshot(RowTree.tree(changing: 2, change), in: store, names: ["w2"], "a snapshot with another \(field)")
        }
    }

    @Test func theDaemonsUnreadRollupNamesItsWorkspace() throws {
        let reports = RowReports(), store = RowTree.store(reports)
        // A workspace whose tree is not mirrored shows the daemon's count.
        _ = reports.during { store.apply(snapshot: RowTree.tree(changing: 3) { $0.screens = [] }) }
        var tree = RowTree.tree(changing: 3) { $0.screens = []; $0.unreadCount = 5 }
        reports.expectSnapshot(tree, in: store, names: ["w3"], "the daemon's unread count")
        tree.workspaces[2].unreadCount = nil
        reports.expectSnapshot(tree, in: store, names: ["w3"], "the daemon's unread count, gone")
    }

    @Test func theStateResourcesOfAWorkspaceNameIt() throws {
        let reports = RowReports(), store = RowTree.store(reports)
        store.apply(.sessionState(.snapshot(SessionStateMirror())))
        let id = ResourceID(rawValue: "ws_1")
        let states: [(String, SessionStateChange)] = [
            ("ephemeral", .workspace(id, ephemeral: true, agentFolder: nil)),
            ("description", .workspace(id, ephemeral: true, agentFolder: nil, notes: .init(description: "notes"))),
            ("task status", .workspace(id, ephemeral: true, agentFolder: nil, notes: .init(description: "notes", taskStatus: .todo))),
        ]
        for (field, change) in states {
            reports.expectWrite(names: ["w1"], "a state delta with another \(field)") { store.apply(.sessionState(.delta([change]))) }
        }
        // The agent folder is no row's: its change alone names nothing.
        let folder = reports.during {
            store.apply(.sessionState(.delta([.workspace(id, ephemeral: true, agentFolder: "/tmp/x", notes: .init(description: "notes", taskStatus: .todo))])))
        }
        #expect(folder.isEmpty, "the agent folder named \(folder)")
        #expect(store.workspace(id: "w1")?.agentFolder == "/tmp/x", "fixture: the delta did not reach the record")
    }

    @Test func aRecordWriteOutsideAnApplyReportsAtOnce() throws {
        let reports = RowReports(), store = RowTree.store(reports)
        let workspace = try #require(store.workspace(id: "w2"))
        reports.expectWrite(names: ["w2"], "a rename outside an apply") { workspace.setName("by hand") }
        reports.expectWrite(names: ["w2"], "a color outside an apply") { workspace.setColor("red") }
    }

    @Test func oneApplyOverThreeWorkspacesIsOneReportOfThoseThree() {
        let reports = RowReports(), store = RowTree.store(reports, count: 6)
        var tree = RowTree.tree(6)
        tree.workspaces[0].name = "one"
        tree.workspaces[2].screens[0].panes[0].tabs[1].title = "three"
        tree.workspaces[4].screens[0].panes[0].focusedAt = 9
        reports.expectSnapshot(tree, in: store, names: ["w1", "w3", "w5"], "a snapshot that changes three of six workspaces")
    }

    @Test func oneEventBatchOverThreeWorkspacesIsOneReportOfThoseThree() {
        let reports = RowReports(), store = RowTree.store(reports, count: 6)
        let batch = [1, 3, 5].enumerated().map { index, w in
            DaemonEventEnvelope(sequence: UInt64(index + 1), event: .titleChanged(surface: RowTree.surface(w, 0), title: "busy \(w)"))
        }
        reports.expectWrite(names: ["w1", "w3", "w5"], "a batch of three titles") { _ = store.apply(batch: batch) }
    }

    @Test func aSnapshotEqualToWhatTheStoreShowsReportsNothing() {
        let reports = RowReports(), store = RowTree.store(reports)
        let equal = reports.during { store.apply(snapshot: RowTree.tree()) }
        #expect(equal.isEmpty, "an equal snapshot reported \(equal)")
    }

    // MARK: The screen's shape (the row's pane shape reads layout, columns, zoom, the active screen and the panes)

    private static func split(_ w: Int, ratio: Double) -> (LayoutNode, [PaneSnapshot]) {
        let first = RowTree.pane(w), second = PaneID(rawValue: first.rawValue + 1)
        let panes = [PaneSnapshot(id: first, resourceID: ResourceID(rawValue: "pane_\(w)"), tabs: [RowTree.tab(w, 0), RowTree.tab(w, 1)]),
                     PaneSnapshot(id: second, resourceID: ResourceID(rawValue: "pane_\(w)_b"), tabs: [RowTree.tab(w, 2)])]
        return (.split(id: nil, resourceID: nil, direction: .right, ratio: ratio, a: .leaf(first), b: .leaf(second)), panes)
    }

    /// ``RowTree/tree(_:)`` with workspace `w` split in two panes at `ratio`.
    private static func splitTree(_ w: Int, ratio: Double, _ more: (inout ScreenSnapshot) -> Void = { _ in }) -> DaemonTree {
        RowTree.tree(changing: w) { workspace in
            let (layout, panes) = split(w, ratio: ratio)
            workspace.screens[0].layout = layout
            workspace.screens[0].panes = panes
            more(&workspace.screens[0])
        }
    }

    @Test func aPaneAddedOrGoneNamesItsWorkspace() {
        let reports = RowReports(), store = RowTree.store(reports)
        reports.expectSnapshot(Self.splitTree(2, ratio: 0.5), in: store, names: ["w2"], "a snapshot with a second pane")
        reports.expectSnapshot(RowTree.tree(), in: store, names: ["w2"], "a snapshot without it")
    }

    @Test func aLayoutChangeAloneNamesItsWorkspace() {
        let reports = RowReports(), store = RowTree.store(reports)
        store.apply(snapshot: Self.splitTree(2, ratio: 0.5))
        // The same panes, another ratio: only `ScreenModel.layout` is written.
        reports.expectSnapshot(Self.splitTree(2, ratio: 0.3), in: store, names: ["w2"], "a snapshot with another split ratio")
    }

    @Test func aLayoutEventNamesItsWorkspace() {
        let reports = RowReports(), store = RowTree.store(reports)
        store.apply(snapshot: Self.splitTree(2, ratio: 0.5))
        let (layout, _) = Self.split(2, ratio: 0.7)
        reports.expectWrite(names: ["w2"], "a layout-changed event with another ratio") {
            _ = store.apply(.layoutChanged(screen: ScreenID(rawValue: 2), layout: ScreenLayoutDelta(layout: layout), transaction: nil))
        }
    }

    @Test func aZoomNamesItsWorkspace() {
        let reports = RowReports(), store = RowTree.store(reports)
        store.apply(snapshot: Self.splitTree(2, ratio: 0.5))
        reports.expectSnapshot(Self.splitTree(2, ratio: 0.5) { $0.zoomedPane = RowTree.pane(2) }, in: store, names: ["w2"], "a snapshot zoomed to a pane")
        reports.expectSnapshot(Self.splitTree(2, ratio: 0.5), in: store, names: ["w2"], "a snapshot with the zoom gone")
    }

    @Test func columnsNameTheirWorkspace() {
        let reports = RowReports(), store = RowTree.store(reports)
        store.apply(snapshot: Self.splitTree(2, ratio: 0.5))
        func columns(_ width: Double) -> DaemonTree {
            Self.splitTree(2, ratio: 0.5) { screen in
                screen.columns = [ColumnSnapshot(id: ColumnID(rawValue: 1), width: width, layout: .leaf(RowTree.pane(2))),
                                  ColumnSnapshot(id: ColumnID(rawValue: 2), width: 1 - width, layout: .leaf(PaneID(rawValue: 21)))]
            }
        }
        reports.expectSnapshot(columns(0.5), in: store, names: ["w2"], "a snapshot with columns")
        reports.expectSnapshot(columns(0.4), in: store, names: ["w2"], "a snapshot with another column width")
    }

    @Test func theActiveScreenNamesItsWorkspace() {
        let reports = RowReports(), store = RowTree.store(reports)
        func twoScreens(active: Int) -> DaemonTree {
            RowTree.tree(changing: 1) { workspace in
                let pane = PaneSnapshot(id: PaneID(rawValue: 19), resourceID: ResourceID(rawValue: "pane_1_s2"), tabs: [RowTree.tab(1, 5)])
                workspace.screens.append(ScreenSnapshot(id: ScreenID(rawValue: 90), resourceID: ResourceID(rawValue: "screen_1_b"),
                                                        layout: .leaf(pane.id), panes: [pane]))
                for index in workspace.screens.indices { workspace.screens[index].active = index == active }
            }
        }
        reports.expectSnapshot(twoScreens(active: 0), in: store, names: ["w1"], "a snapshot with a second screen")
        // The same screens and panes: only each screen's `isActive` is written.
        reports.expectSnapshot(twoScreens(active: 1), in: store, names: ["w1"], "a snapshot whose other screen is active")
    }

    @Test func aHeldTreePublishesItsNetChangeOnce() throws {
        let reports = RowReports(), store = RowTree.store(reports)
        store.apply(snapshot: Self.splitTree(2, ratio: 0.5))
        let screen = try #require(store.screen(ScreenID(rawValue: 2)))
        let (other, _) = Self.split(2, ratio: 0.2)
        let before = screen.layout
        // Held (a pending split's lift and restore): a write and its undo report nothing.
        let roundTrip = reports.during {
            screen.holdTree()
            screen.layout = other
            screen.zoomedPane = RowTree.pane(2)
            screen.layout = before
            screen.zoomedPane = nil
            screen.publishHeldTree()
        }
        #expect(roundTrip.isEmpty, "a held tree that ends as it began reported \(roundTrip)")
        // Held, and the layout and the zoom end as others: one report of the workspace.
        let net = reports.during {
            screen.holdTree()
            screen.layout = other
            screen.zoomedPane = RowTree.pane(2)
            #expect(reports.reports.isEmpty, "a held write reported before the hold ended")
            screen.publishHeldTree()
        }
        #expect(net == [["w2"]], "a held tree that changed reported \(net)")
    }
}
