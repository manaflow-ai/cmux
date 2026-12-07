@testable import CmuxNextDaemon
import Foundation
import Testing

/// Verifies `DaemonEntityBus` net overlay publication, keyed O(1) routing, and `StoreSparseIndex`
/// incremental O(1) maintenance without per-workspace Tasks.
@MainActor @Suite struct DaemonEntityBusAndSparseIndexTests {
    private static func makeStore(workspaces count: Int) -> DaemonStore {
        let store = DaemonStore()
        var wsList: [WorkspaceSnapshot] = []
        wsList.reserveCapacity(count)
        for i in 0..<count {
            let tab = TabSnapshot(
                surface: SurfaceID(rawValue: UInt64(1000 + i)),
                terminalResourceID: i % 3 == 0 ? ResourceID(rawValue: "term_\(i)") : nil,
                tabResourceID: ResourceID(rawValue: "tab_\(i)"),
                kind: i % 3 == 1 ? .browser : .pty,
                title: "Tab \(i)",
                url: i % 3 == 1 ? "https://site\(i).example/page" : nil,
                cwd: i % 3 == 0 ? "/tmp/ws-\(i)" : nil
            )
            let pane = PaneSnapshot(id: PaneID(rawValue: UInt64(100 + i)), resourceID: ResourceID(rawValue: "pane_\(i)"), tabs: [tab])
            let screen = ScreenSnapshot(id: ScreenID(rawValue: UInt64(100 + i)), layout: .leaf(pane.id), panes: [pane])
            wsList.append(WorkspaceSnapshot(
                id: WorkspaceHandle(rawValue: UInt64(100 + i)),
                key: WorkspaceKey(rawValue: "ws-\(i)"),
                resourceID: ResourceID(rawValue: "ws_res_\(i)"),
                name: "Workspace \(i)",
                screens: [screen]
            ))
        }
        store.apply(snapshot: DaemonTree(workspaces: wsList))
        return store
    }

    @Test func keyedListenersReceiveOnlyMatchingEntityDeltas() {
        let store = Self.makeStore(workspaces: 200)
        var targetHits = 0
        var otherHits = 0
        var listHits = 0
        let t1 = store.bus.onWorkspace("ws-42") { _ in targetHits += 1 }
        let t2 = store.bus.onWorkspace("ws-99") { _ in otherHits += 1 }
        let t3 = store.bus.onWorkspaceList { _ in listHits += 1 }
        defer { t1.cancel(); t2.cancel(); t3.cancel() }

        let targetTab = store.tab(surface: SurfaceID(rawValue: 1042))
        #expect(targetTab != nil)
        targetTab?.setTitle("Updated 42", activity: nil)

        #expect(targetHits == 1)
        #expect(otherHits == 0)
        #expect(listHits == 0)
    }

    @Test func sparseIndexMaintainsBrowserTerminalFolderAndAttentionSlicesInO1() {
        let store = Self.makeStore(workspaces: 60)
        #expect(store.sparse.browserTabs.count == 20)
        #expect(store.sparse.terminalResourceIDs.count == 20)
        #expect(store.sparse.folders.count == 20)
        #expect(store.sparse.attentionTabs.isEmpty)
        #expect(store.sparse.faviconTabs.isEmpty)

        let browserRevBefore = store.sparse.browserTabsRevision
        let faviconRevBefore = store.sparse.faviconsRevision
        let folderRevBefore = store.sparse.foldersRevision
        let attentionRevBefore = store.sparse.attentionRevision

        // Mutating a terminal cwd only bumps foldersRevision — not browser, favicon, or attention.
        let termTab = store.tab(surface: SurfaceID(rawValue: 1000))!
        termTab.cwd = "/tmp/brand-new-dir"
        #expect(store.sparse.foldersRevision == folderRevBefore + 1)
        #expect(store.sparse.browserTabsRevision == browserRevBefore)
        #expect(store.sparse.faviconsRevision == faviconRevBefore)
        #expect(store.sparse.attentionRevision == attentionRevBefore)
        #expect(store.sparse.folders.contains("/tmp/brand-new-dir"))

        // Setting a browser tab's favicon bumps only faviconsRevision.
        let browserTab = store.tab(surface: SurfaceID(rawValue: 1001))!
        browserTab.faviconURL = "https://site1.example/custom.png"
        #expect(store.sparse.faviconsRevision == faviconRevBefore + 1)
        #expect(store.sparse.faviconTabs.count == 1)
        #expect(store.sparse.browserTabsRevision == browserRevBefore)
    }

    @Test func sparseIndexCoalescesNoOpOverlayLiftAndRestoreToZeroBumps() {
        let store = Self.makeStore(workspaces: 20)
        // Queue a pending provisional conversation tab on workspace 0, then apply an unrelated background terminal tab.
        let pane0 = PaneID(rawValue: 100)
        let provisional = ProvisionalTab().conversation(ConversationTabRef(agentSession: AgentSessionRef(host: "install:test", hostName: nil)))
        store.intend(.createTab(pane: pane0, provisional: provisional), transaction: .generate())

        let browserRev = store.sparse.browserTabsRevision
        let sessionRev = store.sparse.agentSessionRevision
        let glanceRev = store.sparse.agentGlanceRevision
        let faviconRev = store.sparse.faviconsRevision

        // Unrelated background workspace event lifts + restores the provisional conversation tab identically:
        // zero spurious bumps on unrelated sparse slices.
        let bgSurface = SurfaceID(rawValue: 9999)
        let delta = TabDelta(
            workspace: WorkspaceHandle(rawValue: 105),
            screen: ScreenID(rawValue: 105),
            pane: PaneID(rawValue: 105),
            surface: bgSurface,
            index: 1,
            entity: TabSnapshot(surface: bgSurface, kind: .pty, title: "New Term"),
            clientTransactionID: nil
        )
        _ = store.apply(batch: [DaemonEventEnvelope(sequence: 1, event: .tabAdded(delta))])

        #expect(store.sparse.browserTabsRevision == browserRev)
        #expect(store.sparse.agentSessionRevision == sessionRev)
        #expect(store.sparse.agentGlanceRevision == glanceRev)
        #expect(store.sparse.faviconsRevision == faviconRev)
    }

    @Test func reentrantRegistrationDuringKeyedDeliveryIsPreserved() {
        let store = Self.makeStore(workspaces: 10)
        var firstHits = 0
        var secondHits = 0
        var secondToken: DaemonBusToken?
        let firstToken = store.bus.onWorkspace("ws-3") { _ in
            firstHits += 1
            if secondToken == nil {
                secondToken = store.bus.onWorkspace("ws-3") { _ in secondHits += 1 }
            }
        }
        defer { firstToken.cancel(); secondToken?.cancel() }

        let tab = store.tab(surface: SurfaceID(rawValue: 1003))!
        tab.setTitle("First", activity: nil)
        #expect(firstHits == 1)
        #expect(secondHits == 0)

        tab.setTitle("Second", activity: nil)
        #expect(firstHits == 2)
        #expect(secondHits == 1)
    }
}
