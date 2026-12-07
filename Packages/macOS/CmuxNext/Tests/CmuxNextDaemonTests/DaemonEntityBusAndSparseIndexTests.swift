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
                tabResourceID: ResourceID(rawValue: "tab_\(i)"),
                terminalResourceID: i % 3 == 0 ? ResourceID(rawValue: "term_\(i)") : nil,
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

    @Test func busEmitsDeltasForTabAddRemovePaneSplitMetadataAndSnapshotReset() {
        let store = Self.makeStore(workspaces: 5)
        var batches: [DaemonDeltaBatch] = []
        let token = store.bus.onDeltas { batches.append($0) }
        defer { token.cancel() }

        // 1. Tab added, tab removed, and pane added emit tab/pane/workspace deltas.
        let newSurface = SurfaceID(rawValue: 8888)
        let addedDelta = TabDelta(
            workspace: WorkspaceHandle(rawValue: 100),
            screen: ScreenID(rawValue: 100),
            pane: PaneID(rawValue: 100),
            surface: newSurface,
            index: 1,
            entity: TabSnapshot(surface: newSurface, kind: .pty, title: "Added"),
            clientTransactionID: nil
        )
        _ = store.apply(batch: [DaemonEventEnvelope(sequence: 1, event: .tabAdded(addedDelta))])
        #expect(batches.last?.tabsChanged.isEmpty == false)
        #expect(batches.last?.panesChanged.contains(PaneID(rawValue: 100)) == true)
        #expect(batches.last?.workspacesChanged.contains("ws-0") == true)

        batches.removeAll()
        let closedDelta = TabDelta(
            workspace: WorkspaceHandle(rawValue: 100),
            screen: ScreenID(rawValue: 100),
            pane: PaneID(rawValue: 100),
            surface: newSurface,
            index: nil,
            entity: TabSnapshot(surface: newSurface),
            clientTransactionID: nil
        )
        _ = store.apply(batch: [DaemonEventEnvelope(sequence: 2, event: .tabClosed(closedDelta))])
        #expect(batches.last?.panesChanged.contains(PaneID(rawValue: 100)) == true)
        #expect(batches.last?.workspacesChanged.contains("ws-0") == true)

        batches.removeAll()
        let splitPaneID = PaneID(rawValue: 7777)
        let paneAddedDelta = PaneDelta(
            workspace: WorkspaceHandle(rawValue: 100),
            screen: ScreenID(rawValue: 100),
            pane: splitPaneID,
            index: 1,
            entity: PaneSnapshot(id: splitPaneID, resourceID: ResourceID(rawValue: "pane_split"), tabs: []),
            clientTransactionID: nil
        )
        _ = store.apply(batch: [DaemonEventEnvelope(sequence: 3, event: .paneAdded(paneAddedDelta))])
        #expect(batches.last?.panesChanged.contains(splitPaneID) == true)
        #expect(batches.last?.workspacesChanged.contains("ws-0") == true)

        // 2. Metadata properties (`agentFolder`, `gitBranch`, `pinned`) emit typed deltas.
        batches.removeAll()
        let ws0 = store.workspace(key: WorkspaceKey(rawValue: "ws-0"))!
        ws0.agentFolder = "/tmp/agent-folder"
        #expect(batches.last?.workspacesChanged.contains("ws-0") == true)

        batches.removeAll()
        let tab0 = store.tab(surface: SurfaceID(rawValue: 1000))!
        tab0.gitBranch = "feat/perf"
        #expect(batches.last?.tabsChanged.contains(tab0.id) == true)
        #expect(batches.last?.workspacesChanged.contains("ws-0") == true)

        batches.removeAll()
        tab0.pinned = true
        #expect(batches.last?.tabsChanged.contains(tab0.id) == true)

        // 3. Full snapshot replace (new daemon generation) sets `fullReset == true`.
        batches.removeAll()
        let replacement = WorkspaceSnapshot(
            id: WorkspaceHandle(rawValue: 100),
            key: WorkspaceKey(rawValue: "ws-0"),
            resourceID: ResourceID(rawValue: "ws_res_0"),
            name: "Reconnected",
            screens: [ScreenSnapshot(
                id: ScreenID(rawValue: 100),
                layout: .leaf(PaneID(rawValue: 100)),
                panes: [PaneSnapshot(id: PaneID(rawValue: 100), tabs: [TabSnapshot(surface: SurfaceID(rawValue: 1000), kind: .pty, title: "T0")])]
            )]
        )
        store.apply(snapshot: DaemonTree(generation: DaemonGeneration(rawValue: "reconnect"), workspaces: [replacement]))
        #expect(batches.last?.fullReset == true)
    }

    @Test func busSuppressesPhantomOverlayDeltasOnUnrelatedDaemonEvent() {
        let store = Self.makeStore(workspaces: 10)
        // Queue pending provisional tab on workspace 0.
        let pane0 = PaneID(rawValue: 100)
        let provisional = ProvisionalTab().conversation(ConversationTabRef(agentSession: AgentSessionRef(host: "install:test", hostName: nil)))
        store.intend(.createTab(pane: pane0, provisional: provisional), transaction: .generate())

        var ws0Hits = 0
        var ws5Hits = 0
        let t0 = store.bus.onWorkspace("ws-0") { _ in ws0Hits += 1 }
        let t5 = store.bus.onWorkspace("ws-5") { _ in ws5Hits += 1 }
        defer { t0.cancel(); t5.cancel() }

        // Apply unrelated tab addition on workspace 5: overlay lifts & restores ws-0 identically -> 0 phantom deltas for ws-0!
        let bgSurface = SurfaceID(rawValue: 9555)
        let delta = TabDelta(
            workspace: WorkspaceHandle(rawValue: 105),
            screen: ScreenID(rawValue: 105),
            pane: PaneID(rawValue: 105),
            surface: bgSurface,
            index: 1,
            entity: TabSnapshot(surface: bgSurface, kind: .pty, title: "BG"),
            clientTransactionID: nil
        )
        _ = store.apply(batch: [DaemonEventEnvelope(sequence: 1, event: .tabAdded(delta))])
        #expect(ws0Hits == 0, "unrelated daemon event must emit 0 phantom overlay deltas for ws-0")
        #expect(ws5Hits == 1)
    }

    @Test func sparseIndexGatesTerminalResourceOnPtyAndKeepsDeterministicOrder() {
        let store = Self.makeStore(workspaces: 12)
        // Non-pty tab with a terminalResourceID must NOT appear in `terminalResourceIDs`.
        let browserTab = store.tab(surface: SurfaceID(rawValue: 1001))!
        #expect(browserTab.kind == .browser)
        browserTab.terminalResourceID = ResourceID(rawValue: "term_should_ignore")
        #expect(!store.sparse.terminalResourceIDs.contains("term_should_ignore"))

        // Deterministic insertion order across repeated reads.
        let firstBrowserOrder = store.sparse.browserTabs.map(\.tab.id)
        let secondBrowserOrder = store.sparse.browserTabs.map(\.tab.id)
        #expect(firstBrowserOrder == secondBrowserOrder)
        #expect(firstBrowserOrder.count == 4)
    }

    /// Regression test for launch-snapshot exclusivity crash (`applyProvisional(snapshot:)` ->
    /// `rebuildIndex()` -> `StoreIndex.key` -> `StoreSparseIndex.indexTab` / `removeTab`) and
    /// active bus listeners reading `store.index` during `applyProvisional`, `apply`, and unheld
    /// `index.remove` calls.
    @Test func applyProvisionalSnapshotAndTabRemovalDoNotViolateIndexExclusivityWithActiveBusListeners() {
        let store = DaemonStore()
        var listenerReadCount = 0
        var lastBatches: [DaemonDeltaBatch] = []
        let token = store.bus.onDeltas { batch in
            lastBatches.append(batch)
            // Every active subscriber reads `store.index` during delivery (must never trigger exclusivity trap).
            for id in store.indexedWorkspaceIDs {
                if store.workspace(indexedID: id) != nil { listenerReadCount += 1 }
            }
            _ = store.tab(surface: SurfaceID(rawValue: 2000))
            _ = store.pane(PaneID(rawValue: 200))
        }
        defer { token.cancel() }

        let tab0 = TabSnapshot(surface: SurfaceID(rawValue: 2000), tabResourceID: ResourceID(rawValue: "tab_prov_0"), kind: .pty, title: "Shell 0")
        let tab1 = TabSnapshot(surface: SurfaceID(rawValue: 2001), tabResourceID: ResourceID(rawValue: "tab_prov_1"), kind: .browser, title: "Page 1", url: "https://example.com")
        let pane0 = PaneSnapshot(id: PaneID(rawValue: 200), resourceID: ResourceID(rawValue: "pane_prov_0"), tabs: [tab0, tab1])
        let screen0 = ScreenSnapshot(id: ScreenID(rawValue: 200), layout: .leaf(pane0.id), panes: [pane0])
        let ws0 = WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 200), key: WorkspaceKey(rawValue: "ws-prov-0"), resourceID: ResourceID(rawValue: "ws_prov_0"), name: "Provisional", screens: [screen0])
        let tree = DaemonTree(generation: DaemonGeneration(rawValue: "prov-1"), workspaces: [ws0])

        // 1. Provisional launch snapshot (exact `launch-snapshot.json` startup path).
        store.applyProvisional(snapshot: tree)
        #expect(store.isProvisional)
        #expect(lastBatches.last?.fullReset == true)
        #expect(store.tab(surface: SurfaceID(rawValue: 2000)) != nil)
        #expect(listenerReadCount > 0)

        // 2. Live snapshot takeover on top of provisional models.
        lastBatches.removeAll()
        store.apply(snapshot: tree)
        #expect(store.isLoaded)
        #expect(!store.isProvisional)
        #expect(lastBatches.last?.fullReset == true)

        // 3. Direct unheld `index.remove(tab)` (exercising `removeTab` + bus flush with active listener reading `store.index`).
        lastBatches.removeAll()
        let removedTab = store.tab(surface: SurfaceID(rawValue: 2001))!
        store.index.remove(removedTab)
        #expect(lastBatches.count == 1)
        #expect(lastBatches.last?.tabsChanged.contains(removedTab.id) == true)
        #expect(lastBatches.last?.panesChanged.contains(PaneID(rawValue: 200)) == true)
        #expect(store.tab(surface: SurfaceID(rawValue: 2001)) == nil)
    }
}
