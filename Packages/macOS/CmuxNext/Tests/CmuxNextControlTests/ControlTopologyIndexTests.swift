@testable import CmuxNextControl
import CmuxNextDaemon
import Foundation
import Testing

@Suite(.timeLimit(.minutes(1)))
struct ControlTopologyIndexTests {
    private static func makeTopology(workspaces count: Int) -> ControlTopology {
        var topology = ControlTopology()
        topology.isLoaded = true
        var list: [ControlWorkspaceInfo] = []
        list.reserveCapacity(count)
        for i in 0..<count {
            var tab = ControlTabInfo(
                id: "tab_\(i)",
                surface: "surf_\(i)",
                kind: "browser",
                title: "Tab \(i)",
                terminalID: "term_\(i)",
                url: "https://example.com/\(i)"
            )
            tab.terminalResourceID = "term_res_\(i)"
            let pane = ControlPaneInfo(
                id: "pane_\(i)",
                handle: "ph_\(i)",
                selectedTabID: tab.id,
                tabs: [tab]
            )
            let screen = ControlScreenInfo(
                id: "scr_\(i)",
                handle: "sh_\(i)",
                panes: [pane]
            )
            var ws = ControlWorkspaceInfo(
                id: "ws_key_\(i)",
                handle: "wh_\(i)",
                name: "Workspace \(i)",
                screens: [screen],
                sessionID: i % 2 == 0 ? nil : "remote-session"
            )
            ws.resourceID = "ws_res_\(i)"
            list.append(ws)
        }
        topology.workspaces = list
        return topology
    }

    @Test("Indexed ControlTopology lookups match linear scan and stay Hashable/Equatable across index population")
    func indexedLookupsAndEquality() {
        let topologyRaw = Self.makeTopology(workspaces: 20)
        let topologyA = topologyRaw.indexed()
        var topologyB = topologyRaw

        // Populate index on A, leave B unpopulated: must remain equal with identical hash.
        #expect(topologyA.workspace(exactID: "ws_key_17")?.resourceID == "ws_res_17")
        #expect(!topologyA.needsIndex)
        #expect(topologyB.needsIndex)
        #expect(topologyA == topologyB)
        #expect(topologyA.hashValue == topologyB.hashValue)

        #expect(topologyA.workspace(id: "ws_res_12")?.id == "ws_key_12")
        #expect(topologyA.workspace(id: "wh_12")?.id == "ws_key_12")
        #expect(topologyA.workspace(holdingTabID: "tab_19")?.id == "ws_key_19")
        #expect(topologyA.screen(handle: "sh_15")?.id == "scr_15")
        #expect(topologyA.pane(handle: "ph_15")?.id == "pane_15")
        #expect(topologyA.tab(surface: "surf_15")?.id == "tab_15")
        #expect(topologyA.tab(terminalID: "term_15")?.terminalResourceID == "term_res_15")
        #expect(topologyA.tabID(ofTerminal: "term_res_15") == "tab_15")

        #expect(PublicIDTargetResolver.publicID(of: DaemonCreatedObject(.workspace, "ws_key_14"), in: topologyA) == "ws_res_14")
        #expect(PublicIDTargetResolver.publicID(of: DaemonCreatedObject(.screen, "sh_14"), in: topologyA) == "scr_14")
        #expect(PublicIDTargetResolver.publicID(of: DaemonCreatedObject(.pane, "ph_14"), in: topologyA) == "pane_14")
        #expect(PublicIDTargetResolver.publicID(of: DaemonCreatedObject(.tab, "surf_14"), in: topologyA) == "tab_14")
        #expect(PublicIDTargetResolver.publicID(of: DaemonCreatedObject(.terminal, "term_14"), in: topologyA) == "term_res_14")

        // Mutating workspaces invalidates the cached index on B without affecting A.
        topologyB.ensureIndexed()
        #expect(!topologyB.needsIndex)
        topologyB.workspaces.removeLast()
        #expect(topologyB.needsIndex)
        #expect(topologyB.workspace(exactID: "ws_key_19") == nil)
        #expect(topologyA.workspace(exactID: "ws_key_19") != nil)

        // ControlSnapshotStore.current populates and caches the topology index per published generation.
        let store = ControlSnapshotStore()
        store.publish(rebuilt: true) { $0.topology = topologyRaw }
        let fetched = store.current
        #expect(!fetched.topology.needsIndex)
        #expect(fetched.topology.workspace(exactID: "ws_key_17")?.resourceID == "ws_res_17")
    }

    @Test("Cross-session colliding workspace IDs disambiguate by sessionID and pane membership")
    func crossSessionDisambiguation() {
        var topology = Self.makeTopology(workspaces: 2)
        topology.workspaces[0].id = "handle:1"
        topology.workspaces[0].sessionID = nil
        topology.workspaces[1].id = "handle:1"
        topology.workspaces[1].sessionID = "remote-1"
        topology.ensureIndexed()

        #expect(topology.workspace("handle:1", inSession: nil, containsPane: "pane_0"))
        #expect(!topology.workspace("handle:1", inSession: "remote-1", containsPane: "pane_0"))
        #expect(topology.workspace("handle:1", inSession: "remote-1", containsPane: "pane_1"))
        #expect(!topology.workspace("handle:1", inSession: nil, containsPane: "pane_1"))
    }

    @Test("Microbenchmark: ControlTopology O(N) scan vs O(1) indexed lookup at 2,000 workspaces")
    func topologyLookupBenchmark() {
        let count = 2_000
        let store = ControlSnapshotStore()
        store.publish(rebuilt: true) { $0.topology = Self.makeTopology(workspaces: count) }
        // First read populates and caches the value-type index off the main actor.
        let topology = store.current.topology

        let indices = stride(from: count / 2, to: count, by: 5).map { $0 }
        let clock = ContinuousClock()

        var beforeHits = 0
        let beforeStart = clock.now
        for i in indices {
            let wid = "ws_key_\(i)"
            let tid = "tab_\(i)"
            let pid = "pane_\(i)"
            let sid: String? = i % 2 == 0 ? nil : "remote-session"
            if topology.workspaces.first(where: { $0.id == wid })?.publicID != nil { beforeHits &+= 1 }
            if topology.workspaces.first(where: { ws in
                ws.screens.contains { scr in scr.panes.contains { pane in pane.tabs.contains { $0.id == tid } } }
            }) != nil { beforeHits &+= 1 }
            if topology.workspaces.contains(where: { ws in
                ws.id == wid && ws.sessionID == sid && ws.panes.contains { $0.id == pid }
            }) { beforeHits &+= 1 }
        }
        let beforeElapsed = clock.now - beforeStart

        var afterHits = 0
        let afterStart = clock.now
        for i in indices {
            let wid = "ws_key_\(i)"
            let tid = "tab_\(i)"
            let pid = "pane_\(i)"
            let sid: String? = i % 2 == 0 ? nil : "remote-session"
            if PublicIDTargetResolver.publicID(of: DaemonCreatedObject(.workspace, wid), in: topology) != nil { afterHits &+= 1 }
            if topology.workspace(holdingTabID: tid) != nil { afterHits &+= 1 }
            if topology.workspace(wid, inSession: sid, containsPane: pid) { afterHits &+= 1 }
        }
        let afterElapsed = clock.now - afterStart

        #expect(beforeHits == indices.count * 3)
        #expect(afterHits == beforeHits)
        let beforeMs = Double(beforeElapsed.components.seconds) * 1_000
            + Double(beforeElapsed.components.attoseconds) / 1e15
        let afterMs = Double(afterElapsed.components.seconds) * 1_000
            + Double(afterElapsed.components.attoseconds) / 1e15
        let speedup = afterMs > 0 ? beforeMs / afterMs : 0
        print(String(
            format: "BENCH topology-scan N=%d (%d ops): BEFORE=%.2fms AFTER=%.3fms speedup=%.1fx",
            count, indices.count * 3, beforeMs, afterMs, speedup
        ))
        #expect(afterElapsed < beforeElapsed)
    }
}
