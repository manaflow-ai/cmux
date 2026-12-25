import CmuxNextCompat
import CmuxNextWakeupsTestSupport
import Foundation
import Observation
import os
import Testing
@testable import CmuxNextDaemon

@MainActor
struct StoreIndexRebuildPerfTests {
    private static func makeTree(workspaces: Int, panesPerWorkspace: Int, tabsPerPane: Int,
                                 includeProvisional: Bool = false, duplicatePaneIDs: Bool = false,
                                 sharedTerminalResource: Bool = false) -> DaemonTree {
        var surfaceCounter: UInt64 = 1
        var paneCounter: UInt64 = 1
        var screenCounter: UInt64 = 1
        var wsList: [WorkspaceSnapshot] = []
        wsList.reserveCapacity(workspaces)
        for w in 0..<workspaces {
            var panes: [PaneSnapshot] = []
            panes.reserveCapacity(panesPerWorkspace)
            for p in 0..<panesPerWorkspace {
                let paneHandle = PaneID(rawValue: paneCounter)
                paneCounter += 1
                var tabs: [TabSnapshot] = []
                tabs.reserveCapacity(tabsPerPane)
                for t in 0..<tabsPerPane {
                    let s = surfaceCounter
                    surfaceCounter += 1
                    let isProv = includeProvisional && (t == 0 && w % 5 == 0)
                    let surface = isProv ? SurfaceID(rawValue: 0x8000_0000_0000_0000 | s) : SurfaceID(rawValue: s)
                    let termRes = sharedTerminalResource && t == 0
                        ? ResourceID(rawValue: "term_shared_\(w % 7)")
                        : ResourceID(rawValue: "term_\(s)")
                    let isAgent = (t % 3 == 0)
                    var tab = TabSnapshot(
                        surface: surface,
                        tabResourceID: ResourceID(rawValue: "tab_\(s)"),
                        terminalID: TerminalID(rawValue: "term_id_\(s)"),
                        terminalResourceID: termRes,
                        kind: isAgent ? .conversation : .pty
                    )
                    if isAgent {
                        tab.conversation = ConversationTabRef(
                            agentSession: AgentSessionRef(host: "install:test", hostName: nil, session: "sess_\(w)_\(p)_\(t)")
                        )
                    }
                    tabs.append(tab)
                }
                let paneRes = duplicatePaneIDs
                    ? ResourceID(rawValue: "pane_dup_\(p)")
                    : ResourceID(rawValue: "pane_\(paneHandle.rawValue)")
                var pane = PaneSnapshot(id: paneHandle, resourceID: paneRes, tabs: tabs)
                if let firstSurface = tabs.first?.surface {
                    pane.tabGroups = [
                        TabGroupSnapshot(id: TabGroupID(rawValue: "grp_\(paneHandle.rawValue)"),
                                         surfaces: [firstSurface], pane: paneHandle),
                    ]
                }
                panes.append(pane)
            }
            let screenHandle = ScreenID(rawValue: screenCounter)
            screenCounter += 1
            let firstPane = panes[0].id
            let screen = ScreenSnapshot(
                id: screenHandle,
                resourceID: ResourceID(rawValue: "scr_\(screenHandle.rawValue)"),
                active: true,
                activePane: firstPane,
                layout: .leaf(firstPane),
                panes: panes
            )
            wsList.append(WorkspaceSnapshot(
                id: WorkspaceHandle(rawValue: UInt64(w + 1)),
                key: WorkspaceKey(rawValue: "ws_key_\(w)"),
                resourceID: ResourceID(rawValue: "ws_res_\(w)"),
                name: "Workspace \(w)",
                screens: [screen]
            ))
        }
        return DaemonTree(workspaceRevision: 1, workspaces: wsList)
    }

    /// Reference implementation matching the previous `StoreIndex.rebuild(_:)` (looping `insert(_:)`
    /// without pre-sizing and scanning all workspace maps for wait wakeups).
    private static func rebuildBaseline(_ index: inout StoreIndex, workspaces: [WorkspaceModel]) {
        let counted = index.indexedRecords
        let owner = index.ownerStoreID
        let waits = index.workspaceResourceWaits
        let keyedBefore = index.workspacesByResource
        let keyWaits = index.workspaceKeyWaits
        let keysBefore = index.workspacesByKey
        let takenPanes = index.takenPaneMembership
        for lookup in Array(index.tabWaits.ids) { index.noteTabLookup(lookup) }
        let (tabCells, tabsBefore) = (index.tabWaits, index.tabLookupsBefore)
        for entry in index.entries.values {
            if let tab = entry.record as? TabModel, tab.storeOwnerID == owner { tab.storeOwnerID = nil }
        }
        index = StoreIndex(ownerStoreID: owner)
        (index.tabWaits, index.tabLookupsBefore) = (tabCells, tabsBefore)
        index.indexedRecords = counted
        index.takenPaneMembership = takenPanes
        for workspace in workspaces { index.insert(workspace) }
        index.workspaceResourceWaits = waits
        for (id, record) in keyedBefore where index.workspacesByResource[id] !== record { waits.touch(id) }
        for (id, record) in index.workspacesByResource where keyedBefore[id] !== record { waits.touch(id) }
        index.workspaceKeyWaits = keyWaits
        for (key, record) in keysBefore where index.workspacesByKey[key] !== record { keyWaits.touch(key) }
        for (key, record) in index.workspacesByKey where keysBefore[key] !== record { keyWaits.touch(key) }
        index.tabOrderChanged = true
    }

    @Test func rebuildMatchesBaselineAcrossEmptyRealisticAndAdversarialTrees() {
        let trees: [DaemonTree] = [
            DaemonTree(workspaceRevision: 1, workspaces: []),
            Self.makeTree(workspaces: 40, panesPerWorkspace: 3, tabsPerPane: 4,
                          includeProvisional: true, duplicatePaneIDs: true, sharedTerminalResource: true),
        ]
        for tree in trees {
            let store = DaemonStore()
            store.applyProvisional(snapshot: tree)
            let workspaces = store.workspaces

            var baseline = StoreIndex(ownerStoreID: ObjectIdentifier(store))
            var optimized = StoreIndex(ownerStoreID: ObjectIdentifier(store))

            Self.rebuildBaseline(&baseline, workspaces: workspaces)
            optimized.rebuild(workspaces)

            #expect(optimized.indexedRecords == baseline.indexedRecords)
            #expect(optimized.provisionalTabCount == baseline.provisionalTabCount)
            #expect(optimized.entries.count == baseline.entries.count)
            #expect(optimized.workspacesByHandle.count == baseline.workspacesByHandle.count)
            #expect(optimized.workspacesByID.count == baseline.workspacesByID.count)
            #expect(optimized.workspacesByKey.count == baseline.workspacesByKey.count)
            #expect(optimized.workspacesByResource.count == baseline.workspacesByResource.count)
            #expect(optimized.screensByHandle.count == baseline.screensByHandle.count)
            #expect(optimized.screensByID.count == baseline.screensByID.count)
            #expect(optimized.screensByResource.count == baseline.screensByResource.count)
            #expect(optimized.panesByHandle.count == baseline.panesByHandle.count)
            #expect(optimized.panesByResource.count == baseline.panesByResource.count)
            #expect(optimized.paneRecordsByID == baseline.paneRecordsByID)
            #expect(optimized.tabGroupsByID.count == baseline.tabGroupsByID.count)
            #expect(optimized.tabsBySurface.count == baseline.tabsBySurface.count)
            #expect(optimized.recordsBySurface == baseline.recordsBySurface)
            #expect(optimized.tabsByID.count == baseline.tabsByID.count)
            #expect(optimized.tabsByTerminal.count == baseline.tabsByTerminal.count)
            #expect(optimized.tabsByResource.count == baseline.tabsByResource.count)
            #expect(optimized.tabsByTerminalResource.count == baseline.tabsByTerminalResource.count)
            #expect(optimized.recordsByTerminalResource == baseline.recordsByTerminalResource)
            #expect(optimized.recordsByAgentSession == baseline.recordsByAgentSession)
            #expect(optimized.takeTabListChange() == baseline.takeTabListChange())
            #expect(optimized.takePaneListChange() == baseline.takePaneListChange())

            for workspace in workspaces {
                for screen in workspace.screens {
                    #expect(optimized.workspace(holding: screen) === workspace)
                    for pane in screen.panes {
                        #expect(optimized.screen(holding: pane) === screen)
                        #expect(optimized.pane(id: pane.id) === baseline.pane(id: pane.id))
                        for tab in pane.tabs {
                            #expect(optimized.pane(holding: tab) === pane)
                            #expect(optimized.tabsByID[tab.id] === tab)
                            #expect(tab.storeOwnerID == ObjectIdentifier(store))
                            if let termRes = tab.terminalResourceID {
                                #expect(optimized.tabs(terminalResource: termRes).count == baseline.tabs(terminalResource: termRes).count)
                            }
                            if let sess = tab.agentSession?.session {
                                #expect(optimized.tabs(agentSession: sess).count == baseline.tabs(agentSession: sess).count)
                            }
                        }
                    }
                }
            }
        }
    }

    @Test func rebuildWaitWakeupsAndStaleOwnerClearingMatchSemantics() {
        let store = DaemonStore()
        let firstTree = Self.makeTree(workspaces: 4, panesPerWorkspace: 1, tabsPerPane: 2)
        store.applyProvisional(snapshot: firstTree)
        let firstTab = store.workspaces[3].screens[0].panes[0].tabs[0]
        #expect(firstTab.storeOwnerID == ObjectIdentifier(store))
        #expect(store.restoredTabIDs.count == 8)

        let resourceWoken = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = store.listedWorkspace(resourceID: ResourceID(rawValue: "ws_res_3"))
        } onChange: {
            resourceWoken.withLock { $0 = true }
        }
        let keyWoken = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = store.listsConversationTab(inWorkspace: "ws_key_3")
        } onChange: {
            keyWoken.withLock { $0 = true }
        }

        let smallerTree = Self.makeTree(workspaces: 2, panesPerWorkspace: 1, tabsPerPane: 2)
        store.apply(snapshot: smallerTree)
        #expect(resourceWoken.withLock { $0 })
        #expect(keyWoken.withLock { $0 })
        #expect(firstTab.storeOwnerID == nil)
        #expect(store.restoredTabIDs.count == 4)
    }

    @Test func nilMirrorSessionOverlaySkipsWalkUntilSnapshotArrives() {
        let store = DaemonStore()
        let tree = Self.makeTree(workspaces: 10, panesPerWorkspace: 2, tabsPerPane: 3)
        store.applyProvisional(snapshot: tree)
        #expect(store.session.mirror == nil)
        // Applying a non-nil session snapshot must lay state over every matching workspace/tab.
        let wsRes = ResourceID(rawValue: "ws_res_0")
        var mirror = SessionStateMirror()
        mirror.ephemeralWorkspaces = [wsRes]
        store.session.apply(.snapshot(mirror), in: store)
        #expect(store.workspaces[0].ephemeral == true)
        #expect(store.workspaces[1].ephemeral == false)
    }

    @Test func rebuildBenchmarkRealisticAndAdversarialScale() {
        let configs: [(label: String, workspaces: Int, panes: Int, tabs: Int, rounds: Int)] = [
            ("realistic_150ws_1800tabs", 150, 4, 3, 12),
            ("adversarial_1000ws_6000tabs", 1_000, 2, 3, 5),
        ]
        let clock = ContinuousClock()
        for cfg in configs {
            let tree = Self.makeTree(workspaces: cfg.workspaces, panesPerWorkspace: cfg.panes, tabsPerPane: cfg.tabs)
            let store = DaemonStore()
            store.applyProvisional(snapshot: tree)
            let workspaces = store.workspaces

            var baseIdx = StoreIndex(ownerStoreID: ObjectIdentifier(store))
            let baseStart = clock.now
            for _ in 0..<cfg.rounds {
                Self.rebuildBaseline(&baseIdx, workspaces: workspaces)
            }
            let baseElapsed = baseStart.duration(to: clock.now)

            var fastIdx = StoreIndex(ownerStoreID: ObjectIdentifier(store))
            let fastStart = clock.now
            for _ in 0..<cfg.rounds {
                fastIdx.rebuild(workspaces)
            }
            let fastElapsed = fastStart.duration(to: clock.now)

            let baseMs = (Double(baseElapsed.components.seconds) * 1_000.0 + Double(baseElapsed.components.attoseconds) / 1e15) / Double(cfg.rounds)
            let fastMs = (Double(fastElapsed.components.seconds) * 1_000.0 + Double(fastElapsed.components.attoseconds) / 1e15) / Double(cfg.rounds)
            let speedup = baseMs / max(fastMs, 1e-6)
            print(String(format: "BENCH StoreIndex.rebuild [%@]: before=%.3fms after=%.3fms speedup=%.2fx", cfg.label, baseMs, fastMs, speedup))
            #expect(fastIdx.entries.count == baseIdx.entries.count)
            #expect(fastMs < baseMs)
        }
    }
}
