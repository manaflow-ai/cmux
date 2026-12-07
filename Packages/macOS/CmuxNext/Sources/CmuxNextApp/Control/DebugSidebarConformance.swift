#if DEBUG || CMUX_BENCH_HOOKS
import AppKit
import CmuxNextAgentLanes
import CmuxNextBridge
import struct CmuxNextDaemon.DaemonChurnFixture
import CmuxNextRemote
import CmuxNextSettings
import CmuxNextSidebar

/// `debug.sidebar_conformance`: the App's half (the window's rows mapped again by the app's own pass, and fixture
/// machines); the params, the comparison and the list's verbs are `SidebarView.debugConformance*` (CmuxNextSidebar).
@MainActor enum DebugSidebarConformance {
    static func handle(_ params: [String: JSONValue], services: AppServices) -> JSONValue {
        let first = services.windows.controllers.first
        if case let .object(machine)? = params["machine"], let first { return json(Self.machine(machine, services: services, window: first.state)) }
        // `resolve: [ref]`: each workspace's public id (`ws_…`, as an action answers it) to the id its row has.
        if let refs = params["resolve"]?.arrayValue?.compactMap(\.stringValue) {
            return json(["resolved": Dictionary(refs.compactMap { ref in services.machines.daemons.lazy.compactMap { $0.store.workspace(resourceID: .init(rawValue: ref))?.id }.first.map { (ref, $0) } }, uniquingKeysWith: { first, _ in first })])
        }
        if let reply = first?.sidebar.container.sidebarView.debugConformanceCommand(params) { return json(reply) }
        var total = 0, limit = params["limit"]?.intValue ?? 40
        let windows = services.windows.controllers.map { controller -> [String: Any] in
            var report = params["check"]?.boolValue == false ? [:] : autoreleasepool { check(controller.sidebar, window: controller.state, services: services, limit: limit) } // a check's autoreleased rows end with it
            total += report["diff_count"] as? Int ?? 0
            report["window"] = controller.state.id
            if let shown = controller.sidebar.container.sidebarView.debugConformanceShown(params) { report["shown"] = shown }
            return report
        }
        return json(["diff_count": total, "windows": windows] as [String: Any])
    }

    private static func json(_ object: Any) -> JSONValue { JSONValue(foundation: object) ?? .null }

    /// `machine {add, flip, rename, name, tabs}`: fixture SSH machines (`DaemonChurnFixture`), each one's workspace
    /// claimed by the first window so its row lists.
    static func machine(_ params: [String: JSONValue], services: AppServices, window: WindowState) -> [String: Any] {
        let fixture = { services.machines.ssh.filter { $0.daemon.store.registryID?.hasPrefix("s-churn-") == true } }, seeded = fixture().count
        for index in seeded..<(seeded + max(0, params["add"]?.intValue ?? 0)) {
            guard let host = try? SSHHost(destination: SSHDestination(parsing: "bench@churn-\(index).invalid")).named("Churn \(index)") else { continue }
            let session = SSHMachineSession(host: host, binary: URL(fileURLWithPath: "/usr/bin/false"),
                                            paths: SSHPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent("cn-churn-\(index)", isDirectory: true)),
                                            environment: { [:] }, mainWork: services.mainWork, rows: services.rowChanges)
            services.machines.add(session); DaemonChurnFixture.seed(session.daemon.store, index: index)
            for workspace in session.daemon.store.workspaces { services.windows.claim(workspaceID: workspace.id, in: window, select: false) }
        }
        let machines = fixture()
        if let index = params["flip"]?.intValue, machines.indices.contains(index) { DaemonChurnFixture.flip(machines[index].daemon.store, index: index) }
        if let index = params["rename"]?.intValue, machines.indices.contains(index) {
            DaemonChurnFixture.rename(machines[index].daemon.store, index: index, name: params["name"]?.stringValue ?? "churn \(index)", tabs: params["tabs"]?.intValue ?? 1)
        }
        return ["machines": machines.count, "workspaces": machines.map { $0.daemon.store.workspaces.map(\.id) }]
    }

    /// One window against every row mapped now, by the app's pass, into a feed of the check's own (its scheduled
    /// work never runs), so nothing the window's feed remembers is read.
    static func check(_ bridge: SidebarBridge, window: WindowState, services: AppServices, limit: Int) -> [String: Any] {
        let fresh = SidebarRowFeed(schedule: { _ in }), chiefs = services.home.chiefFaces
        let (passed, launching, _) = SidebarBridge.passSections(services, window: window, feed: fresh, faces: bridge.faceBuffers,
                                                                rows: fresh.laneRowSource(chiefAvatar: { SidebarChiefAvatar(home: chiefs[$0]) }))
        let oracle = SidebarRowSection.decorated(fresh.fill(passed), services.sidebarCustomization.rowDecorations)
        fresh.reset()
        var report = bridge.container.sidebarView.debugConformance(limit: limit, fresh: oracle)
        (report["launching"], report["space"]) = (launching, window.profileID.rawValue); return report
    }
}
#endif
