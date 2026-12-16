import CmuxNextDaemon
@testable import CmuxNextWorkspaceRepair
import Testing

/// A window's dock stays empty on purpose (Austin 2026-12-10): its last tab closing neither closes it nor refills
/// it, and a new empty dock gets no composer by itself; the empty Dock page's New Chat and New Terminal fill it.
@MainActor struct EmptyWorkspaceRepairDockTests {
    typealias Fixture = EmptyWorkspaceRepairCostTests
    final class Count { var value = 0 }

    @Test func aDocksLastTabClosingKeepsItEmpty() async throws {
        let store = DaemonStore()
        store.apply(snapshot: DaemonTree(workspaceRevision: 10, workspaces: [Fixture.workspace(1), Fixture.workspace(2)]))
        let closes = Count(), terminals = Count(), pages = Count()
        let repair = EmptyWorkspaceRepair(store: store, create: { _ in terminals.value += 1; return nil }, close: { _ in closes.value += 1 },
                                          cause: { _ in .tabClosed }, canCreate: { true }, epoch: { 1 }, isLive: { true })
        repair.createFirst = { _ in pages.value += 1; return nil }
        repair.keepsEmpty = { $0.rawValue == "ws-1" }
        await Fixture.settle { repair.visited >= 2 }

        store.apply(try Fixture.paneClosed(workspace: 1))
        let dock = try #require(store.workspaces.first { $0.key?.rawValue == "ws-1" })
        repair.check(dock, opensFirstTab: true) { _ in }
        // A sidebar workspace's last tab still closes it: the dock's close is the only one kept.
        store.apply(try Fixture.paneClosed(workspace: 2))
        await Fixture.settle { closes.value == 1 }
        #expect(closes.value == 1, "only the undocked workspace closes")
        #expect(terminals.value == 0 && pages.value == 0, "the emptied dock got no tab by itself")
        #expect(!repair.isSettling(WorkspaceKey(rawValue: "ws-1")), "the empty Dock page shows, not a settling blank")
    }

    @Test func aNewEmptyDockGetsNoComposerUntilAsked() async throws {
        let store = DaemonStore()
        store.apply(snapshot: DaemonTree(workspaceRevision: 10, workspaces: [Fixture.workspace(1, panes: false)]))
        let terminals = Count(), pages = Count()
        let repair = EmptyWorkspaceRepair(store: store, create: { _ in terminals.value += 1; return nil }, close: { _ in },
                                          cause: { _ in .tabClosed }, canCreate: { true }, epoch: { 1 }, isLive: { true })
        repair.createFirst = { _ in pages.value += 1; return nil }
        repair.keepsEmpty = { _ in true }
        await Fixture.settle { repair.visited >= 1 }
        let dock = try #require(store.workspaces.first)
        let key = WorkspaceKey(rawValue: "ws-1")

        repair.check(dock, opensFirstTab: true) { _ in }
        await Fixture.settle()
        #expect(pages.value == 0 && terminals.value == 0, "the empty Dock page waits for a choice")

        // The page's New Terminal makes a terminal; New Chat (the default) the chat page.
        repair.createFirstTab(key, terminal: true)
        await Fixture.settle { terminals.value == 1 }
        #expect(terminals.value == 1 && pages.value == 0)
        repair.createFirstTab(WorkspaceKey(rawValue: "ws-other-dock"))
        await Fixture.settle { pages.value == 1 }
        #expect(pages.value == 1)
    }

    @Test func chiefAddsOneConversationTabToTheEmptyDock() async throws {
        let store = DaemonStore()
        store.apply(snapshot: DaemonTree(workspaceRevision: 10, workspaces: [Fixture.workspace(1), Fixture.workspace(2, panes: false)]))
        let repair = EmptyWorkspaceRepair(store: store, create: { _ in Issue.record("unexpected terminal"); return nil },
                                          close: { _ in Issue.record("unexpected close") }, cause: { _ in .tabClosed },
                                          canCreate: { true }, epoch: { 1 }, isLive: { true })
        let key = WorkspaceKey(rawValue: "ws-2")
        repair.keepsEmpty = { $0 == key }
        let dock = try #require(store.workspaces.first { $0.key == key })
        let calls = Count(), focused = Count()
        repair.createConversation = { request in
            calls.value += 1
            #expect(request.workspace == dock.handle && request.pane == nil)
            #expect(request.conversation == "conv_chief" && request.agentSession == nil && request.page == nil)
            #expect(request.mutationID != nil)
            return SurfaceID(rawValue: 901)
        }
        for _ in 0..<2 {
            repair.createFirstTab(key, conversation: "conv_chief") { surface in
                #expect(surface == SurfaceID(rawValue: 901))
                focused.value += 1
            }
        }
        await Fixture.settle { focused.value == 1 }
        #expect(calls.value == 1 && focused.value == 1)
    }
}
