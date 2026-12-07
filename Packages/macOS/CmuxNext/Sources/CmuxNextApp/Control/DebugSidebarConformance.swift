#if DEBUG || CMUX_BENCH_HOOKS
import AppKit
import CmuxNextAgentLanes
import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextRemote
import CmuxNextSettings
import CmuxNextSidebar

/// `debug.sidebar_conformance` (DEBUG and bench builds): the sidebar each window shows against a full rebuild of
/// every row from the stores, for scripts/cmux-next/sidebar_conformance.py and `SidebarConformanceTests`.
///
/// The check is independent of how rows are kept up to date: it maps every row of the window again through the
/// app's own structural pass (`SidebarBridge.passSections`) into a row feed made for the check and thrown away, so
/// nothing the window's feed remembers (an armed observation, a keyed change it heard or missed, a parked row) is
/// read. Then it compares, per window:
///
/// - `rows`: each row the sidebar's model holds against the row mapped now, field by field.
/// - `structure`: the sections, groups (name, color, fold, pin, archive) and the order of rows and groups.
/// - `cache`, `layout`, `view`: the list against its model (`SidebarView.debugConformance`).
///
/// Params: none, or `limit` (the diffs returned per window, default 40). `rows: true` adds `shown`: the shown rows
/// (`keys` [id or row key] keeps those, `row_limit` caps them, default 400). `scroll` (0...1) or `scroll_to`
/// (a workspace id) scrolls the first window's list first. `check: false` skips the comparison (with `rows`).
/// `drag {step, key, y}`, `drag_state`, `fold` (a fold row's key), `select {how, workspace}`, `viewport` and
/// `machine {add, flip, rename, name, tabs}` drive and read the list through its own methods (see the list half).
///
/// A check maps every row, so it counts in `debug.sidebar_perf`: read the counters before a check, reset them after.
@MainActor enum DebugSidebarConformance {
    static func handle(_ params: [String: JSONValue], services: AppServices) -> JSONValue {
        let limit = params["limit"]?.intValue ?? 40
        var scrolled: Any = NSNull()
        if let first = services.windows.controllers.first?.sidebar.container.sidebarView {
            if let fraction = params["scroll"]?.doubleValue { scrolled = first.debugConformanceScroll(fraction: fraction) }
            if let id = params["scroll_to"]?.stringValue { scrolled = first.debugConformanceScroll(toWorkspace: id) ?? ["error": "no row"] }
        }
        if let first = services.windows.controllers.first {
            let view = first.sidebar.container.sidebarView
            if case let .object(drag)? = params["drag"] {
                return json(view.debugConformanceDrag(step: drag["step"]?.stringValue ?? "", key: drag["key"]?.stringValue, y: drag["y"]?.doubleValue))
            }
            if params["drag_state"]?.boolValue == true { return json(view.debugConformanceDragState()) }
            if let key = params["fold"]?.stringValue { return json(["toggled": view.debugConformanceToggleFold(key: key)]) }
            if case let .object(select)? = params["select"], let id = select["workspace"]?.stringValue {
                return json(["selection": view.debugConformanceSelect(select["how"]?.stringValue ?? "click", workspace: id)])
            }
            if params["viewport"]?.boolValue == true { return json(view.debugConformanceViewport()) }
            if case let .object(machine)? = params["machine"] { return json(Self.machine(machine, services: services, window: first.state)) }
        }
        let keys = params["keys"]?.arrayValue.map { Set($0.compactMap(\.stringValue)) }
        var total = 0
        let windows = services.windows.controllers.map { controller -> [String: Any] in
            // `check: false`: the shown rows only, no row mapped (a read between checks).
            var report = params["check"]?.boolValue == false ? [:] : check(controller.sidebar, window: controller.state, services: services, limit: limit)
            total += report["diff_count"] as? Int ?? 0
            report["window"] = controller.state.id
            if params["rows"]?.boolValue == true {
                report["shown"] = controller.sidebar.container.sidebarView.debugConformanceRows(keys: keys, limit: params["row_limit"]?.intValue ?? 400)
            }
            return report
        }
        return JSONValue(foundation: ["diff_count": total, "windows": windows, "scrolled": scrolled] as [String: Any]) ?? .null
    }

    private static func json(_ object: Any) -> JSONValue { JSONValue(foundation: object) ?? .null }

    /// `machine {add: N}`: N more fixture SSH machines (`DaemonChurnFixture`: no link, one workspace on one terminal
    /// each), each one's workspace claimed by the first window so its row lists. `{flip: index}` drops or brings back
    /// machine `index`'s link; `{rename: index, name}` applies a snapshot of that machine with its workspace renamed
    /// and `tabs` terminals (default 1), as its daemon's next tree would. Answers the fixture machines and their
    /// workspace ids.
    static func machine(_ params: [String: JSONValue], services: AppServices, window: WindowState) -> [String: Any] {
        let fixture = { services.machines.ssh.filter { $0.daemon.store.registryID?.hasPrefix("s-churn-") == true } }
        let seeded = fixture().count
        for index in seeded..<(seeded + max(0, params["add"]?.intValue ?? 0)) {
            guard let host = try? SSHHost(destination: SSHDestination(parsing: "bench@churn-\(index).invalid")).named("Churn \(index)") else { continue }
            let session = SSHMachineSession(host: host, binary: URL(fileURLWithPath: "/usr/bin/false"),
                                            paths: SSHPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent("cn-churn-\(index)", isDirectory: true)),
                                            environment: { [:] }, mainWork: services.mainWork)
            services.machines.add(session)
            DaemonChurnFixture.seed(session.daemon.store, index: index)
            for workspace in session.daemon.store.workspaces { services.windows.claim(workspaceID: workspace.id, in: window, select: false) }
        }
        let machines = fixture()
        if let index = params["flip"]?.intValue, machines.indices.contains(index) { DaemonChurnFixture.flip(machines[index].daemon.store, index: index) }
        if let index = params["rename"]?.intValue, machines.indices.contains(index) {
            let tabs = (0..<max(1, params["tabs"]?.intValue ?? 1)).map { TabSnapshot(surface: SurfaceID(rawValue: UInt64($0 + 1)), title: "zsh") }
            let pane = PaneSnapshot(id: PaneID(rawValue: 1), tabs: tabs)
            let screen = ScreenSnapshot(id: ScreenID(rawValue: 1), layout: .leaf(pane.id), panes: [pane])
            machines[index].daemon.store.apply(snapshot: DaemonTree(registryID: "s-churn-\(index)", workspaces: [
                WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: WorkspaceKey(rawValue: "churn-\(index)"),
                                  name: params["name"]?.stringValue ?? "churn \(index)", screens: [screen]),
            ]))
        }
        return ["machines": machines.count, "workspaces": machines.map { $0.daemon.store.workspaces.map(\.id) }]
    }

    /// One window: `{quiet, rows, diff_count, levels, diffs}` (the list's report merged in).
    static func check(_ bridge: SidebarBridge, window: WindowState, services: AppServices, limit: Int) -> [String: Any] {
        // Every row mapped now, by the app's pass, into a feed of the check's own (its scheduled work never runs).
        let fresh = SidebarRowFeed(schedule: { _ in })
        let faces = services.home.chiefFaces
        let (passed, launching, _) = SidebarBridge.passSections(services, window: window, feed: fresh,
                                                                rows: fresh.laneRowSource(chiefAvatar: { SidebarChiefAvatar(home: faces[$0]) }))
        let decorations = services.sidebarCustomization.rowDecorations
        let oracle = SidebarSection.decorated(fresh.fill(passed), decorations)
        fresh.reset()
        var report = bridge.container.sidebarView.debugConformance(limit: limit, fresh: oracle)
        report["launching"] = launching
        report["space"] = window.profileID.rawValue
        return report
    }
}
#endif
