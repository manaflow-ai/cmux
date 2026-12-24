import Foundation
import Testing
@testable import CmuxNextDaemon

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct StoreScanLookupPerfTests {
    private static func makeTree(workspaces: Int, panesPerWorkspace: Int = 2, tabsPerPane: Int = 2) -> DaemonTree {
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
                    let isAgent = (t == 0)
                    var tab = TabSnapshot(
                        surface: SurfaceID(rawValue: s),
                        tabResourceID: ResourceID(rawValue: "tab_\(s)"),
                        terminalID: TerminalID(rawValue: "term_id_\(s)"),
                        terminalResourceID: ResourceID(rawValue: "term_\(s)"),
                        kind: isAgent ? .conversation : .pty
                    )
                    if isAgent {
                        tab.conversation = ConversationTabRef(
                            agentSession: AgentSessionRef(
                                host: "install:host-\(w % 3)",
                                hostName: nil,
                                session: t == 0 && w == workspaces - 1 ? nil : "sess_\(w)_\(p)_\(t)"
                            )
                        )
                    }
                    tabs.append(tab)
                }
                panes.append(PaneSnapshot(
                    id: paneHandle,
                    resourceID: ResourceID(rawValue: "pane_\(paneHandle.rawValue)"),
                    tabs: tabs
                ))
            }
            let screenHandle = ScreenID(rawValue: screenCounter)
            screenCounter += 1
            let screen = ScreenSnapshot(
                id: screenHandle,
                resourceID: ResourceID(rawValue: "scr_\(screenHandle.rawValue)"),
                active: true,
                activePane: panes[0].id,
                layout: .leaf(panes[0].id),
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

    @Test("Indexed store lookups match linear scans for workspace, pane, tab, chat, and place")
    func indexedLookupsMatchLinearScan() {
        let store = DaemonStore()
        store.apply(snapshot: Self.makeTree(workspaces: 40, panesPerWorkspace: 2, tabsPerPane: 2))

        let targetWS = store.workspaces[37]
        let targetPane = targetWS.screens[0].panes[1]
        let targetTab = targetPane.tabs[0]
        let unboundTab = store.workspaces[39].screens[0].panes[0].tabs[0]

        #expect(store.workspace(idOrResource: targetWS.id) === targetWS)
        #expect(store.workspace(idOrResource: targetWS.resourceID!.rawValue) === targetWS)
        #expect(store.workspace(idOrResource: "ws_missing") == nil)

        #expect(store.pane(id: targetPane.id) === targetPane)
        #expect(store.pane(id: "pane_missing") == nil)
        #expect(store.pane(resourceID: targetPane.resourceID!) === targetPane)
        #expect(store.pane(resourceID: ResourceID(rawValue: "pane_missing")) == nil)
        #expect(store.tab(resourceID: targetTab.resourceID!) === targetTab)
        #expect(store.tab(resourceID: ResourceID(rawValue: "tab_missing")) == nil)
        #expect(store.workspace(containingPaneID: targetPane.id) === targetWS)
        #expect(store.workspace(containingPaneID: "pane_missing") == nil)

        #expect(store.holdsChat(tab: targetTab.id, host: "install:host-\(37 % 3)", session: "sess_37_1_0"))
        #expect(!store.holdsChat(tab: targetTab.id, host: "install:other", session: "sess_37_1_0"))
        #expect(!store.holdsChat(tab: targetTab.id, host: "install:host-\(37 % 3)", session: "sess_wrong"))
        #expect(store.holdsChat(tab: unboundTab.id, host: "install:host-\(39 % 3)", session: "any_session"))
        #expect(!store.holdsChat(tab: "tab_missing", host: "install:host-0", session: "any_session"))

        #expect(store.tab(agentSession: "sess_37_1_0") === targetTab)
        #expect(store.tab(agentSession: "sess_37_1_0", host: "install:host-\(37 % 3)") === targetTab)
        #expect(store.tab(agentSession: "sess_37_1_0", host: "install:wrong") == nil)

        let placeByRes = store.place(workspace: targetWS.resourceID!.rawValue)
        #expect(placeByRes?.workspace == "Workspace 37")
        let placeByID = store.place(workspace: targetWS.id)
        #expect(placeByID?.workspace == "Workspace 37")
    }

    @Test("workspace(afterReopen:) wakes via listedWorkspace(resourceID:) when resourceID lands in place")
    func afterReopenWakesOnInPlaceResourceID() async {
        let store = DaemonStore()
        var tree = Self.makeTree(workspaces: 5, panesPerWorkspace: 1, tabsPerPane: 1)
        tree.workspaces[4].resourceID = nil
        store.apply(snapshot: tree)

        let targetRes = ResourceID(rawValue: "ws_reopened_4")
        let waiter = Task { @MainActor in
            await store.workspace(afterReopen: targetRes, timeout: .seconds(2))
        }
        await Task.yield()

        tree.workspaceRevision = 2
        tree.workspaces[4].resourceID = targetRes
        store.apply(snapshot: tree)

        let found = await waiter.value
        #expect(found == "ws_key_4")
    }

    @Test("Microbenchmark: O(N) store scan vs O(1) indexed lookup at 1,500 and 5,000 workspaces")
    func storeLookupScalingBenchmark() {
        let clock = ContinuousClock()
        for count in [1_500, 5_000] {
            let store = DaemonStore()
            store.apply(snapshot: Self.makeTree(workspaces: count, panesPerWorkspace: 2, tabsPerPane: 2))

            let sampleIndices = stride(from: count / 2, to: count, by: max(1, count / 400)).map { $0 }
            let wsIDs = sampleIndices.map { store.workspaces[$0].id }
            let wsResIDs = sampleIndices.compactMap { store.workspaces[$0].resourceID }
            let paneIDs = sampleIndices.map { store.workspaces[$0].screens[0].panes[1].id }
            let tabIDs = sampleIndices.map { store.workspaces[$0].screens[0].panes[1].tabs[0].id }

            // BEFORE: linear scans matching the eliminated store-scan patterns
            var scanHits = 0
            let beforeStart = clock.now
            for i in 0..<sampleIndices.count {
                let wid = wsIDs[i]
                let rid = wsResIDs[i]
                let pid = paneIDs[i]
                let tid = tabIDs[i]
                if store.workspaces.first(where: { $0.id == wid }) != nil { scanHits &+= 1 }
                if store.workspaces.first(where: { $0.resourceID == rid }) != nil { scanHits &+= 1 }
                if store.workspaces.lazy.flatMap(\.screens).flatMap(\.panes).first(where: { $0.id == pid }) != nil { scanHits &+= 1 }
                if store.workspaces.lazy.flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs).first(where: { $0.id == tid }) != nil { scanHits &+= 1 }
            }
            let beforeElapsed = clock.now - beforeStart

            // AFTER: O(1) indexed DaemonStore lookups
            var indexHits = 0
            let afterStart = clock.now
            for i in 0..<sampleIndices.count {
                let wid = wsIDs[i]
                let rid = wsResIDs[i]
                let pid = paneIDs[i]
                let tid = tabIDs[i]
                if store.workspace(id: wid) != nil { indexHits &+= 1 }
                if store.listedWorkspace(resourceID: rid) != nil { indexHits &+= 1 }
                if store.pane(id: pid) != nil { indexHits &+= 1 }
                if store.tab(id: tid) != nil { indexHits &+= 1 }
            }
            let afterElapsed = clock.now - afterStart

            #expect(scanHits == sampleIndices.count * 4)
            #expect(indexHits == scanHits)
            let beforeMs = Double(beforeElapsed.components.seconds) * 1_000
                + Double(beforeElapsed.components.attoseconds) / 1e15
            let afterMs = Double(afterElapsed.components.seconds) * 1_000
                + Double(afterElapsed.components.attoseconds) / 1e15
            let speedup = afterMs > 0 ? beforeMs / afterMs : 0
            print(String(
                format: "BENCH store-scan N=%d (%d ops): BEFORE=%.2fms AFTER=%.3fms speedup=%.1fx",
                count, sampleIndices.count * 4, beforeMs, afterMs, speedup
            ))
            #expect(afterElapsed < beforeElapsed)
        }
    }
}
