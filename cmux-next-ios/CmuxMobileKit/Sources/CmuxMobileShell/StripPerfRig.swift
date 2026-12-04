// DEBUG builds only: the paged strip benchmark's in-app side.
#if DEBUG && os(iOS)
import CmuxMobileModel
import CmuxMobileWorkspaces
import Foundation

/// What `StripScrollPerfUITests` asks of the mock workspace `ws-strip` between its gestures
/// (`CMUX_STRIP_PERF=1`), as a Darwin notification `dev.cmux.mobile.stripperf.do.<action>`:
/// - `first`, `middle`, `last`: that tab of the active pane becomes active (the open workspace's
///   own path, `WorkspaceDemoDirector`), so the next gesture starts there.
/// - `close`: the active tab closes, as Close Tab does.
/// - `live-on`, `live-off`: the Mac adds a terminal at the end of the active tab's pane and
///   closes it again, every 0.4 s, until `live-off`.
@MainActor
enum StripPerfRig {
    nonisolated static let prefix = "dev.cmux.mobile.stripperf.do."
    nonisolated static let actions = ["first", "middle", "last", "close", "live-on", "live-off"]
    private static weak var shell: ShellModel?
    private static var live: Task<Void, Never>?
    private static var added = 0

    static func start(_ shell: ShellModel) {
        guard self.shell == nil, ProcessInfo.processInfo.environment["CMUX_STRIP_PERF"] == "1" else { return }
        self.shell = shell
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        for action in actions {
            CFNotificationCenterAddObserver(center, nil, { _, _, name, _, _ in
                guard let raw = name?.rawValue as String? else { return }
                let action = String(raw.dropFirst(StripPerfRig.prefix.count))
                Task { @MainActor in StripPerfRig.run(action) }
            }, (prefix + action) as CFString, nil, .deliverImmediately)
        }
    }

    private static func run(_ action: String) {
        guard let store = shell?.store, let workspace = store.workspace(id: "ws-strip") else { return }
        let active = store.lastActiveTabByWorkspace[workspace.id] ?? workspace.activeTabID
        let pane = workspace.layout?.screens.first?.panes.first { $0.tabIDs.contains(active ?? "") }
            ?? workspace.layout?.screens.first?.panes.first
        let ids = pane?.tabIDs ?? workspace.tabs.map(\.id)
        switch action {
        case "first", "middle", "last":
            guard !ids.isEmpty else { return }
            let id = action == "first" ? ids[0] : action == "last" ? ids[ids.count - 1] : ids[ids.count / 2]
            WorkspaceDemoDirector.shared.post(.activate(id))
        case "close":
            if let active { WorkspaceDemoDirector.shared.post(.close(active)) }
        case "live-on":
            live?.cancel()
            live = Task { @MainActor in
                var adding = true
                while !Task.isCancelled {
                    change(adding: adding)
                    adding.toggle()
                    try? await Task.sleep(for: .milliseconds(400))
                }
            }
        case "live-off":
            live?.cancel()
            live = nil
        default:
            return
        }
    }

    /// The Mac's next list: a terminal added at the end of the active tab's pane, or the one added last gone.
    private static func change(adding: Bool) {
        guard let store = shell?.store, var workspace = store.workspace(id: "ws-strip"), var layout = workspace.layout,
              !layout.screens.isEmpty else { return }
        let active = store.lastActiveTabByWorkspace[workspace.id] ?? workspace.activeTabID
        var panes = layout.screens[0].panes
        let index = panes.firstIndex { $0.tabIDs.contains(active ?? "") } ?? 0
        guard panes.indices.contains(index) else { return }
        if adding {
            added += 1
            let id = "t-strip-bench-\(added)"
            workspace.tabs.append(WorkspaceTab(id: id, kind: .terminal, title: "build \(added)", subtitle: workspace.directory))
            panes[index].tabIDs.append(id)
        } else {
            let id = "t-strip-bench-\(added)"
            guard id != active else { return }
            workspace.tabs.removeAll { $0.id == id }
            for i in panes.indices { panes[i].tabIDs.removeAll { $0 == id } }
        }
        layout.screens[0].panes = panes
        workspace.layout = layout
        let macID = workspace.macID
        store.replaceWorkspaces(macID: macID, with: store.workspaces.filter { $0.macID == macID }.map {
            $0.id == workspace.id ? workspace : $0
        })
    }
}
#endif
