#if DEBUG || CMUX_BENCH_HOOKS
import CmuxNextControl
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextSettings
import Foundation

/// `debug.remote.origin` (DEBUG and bench builds): the computer each create beside a tab takes (``RemoteTerminalService/origin(of:home:)``)
/// and the last New Chat placements (``RemoteTerminalService/chatPlace(besides:home:)``), so a proof script sees why a chat opened where it did.
/// Params: `pane` (resource id or key; optional). Reply: `home_session`, `machines`, `pane` (its tabs with `kind`, `remote`
/// and `origin`, the `selected` and `default` tab), and `places` (newest last).
@MainActor
enum DebugRemoteOrigin {
    typealias JSON = CmuxNextSettings.JSONValue

    private static var places: [JSON] = []

    /// New Chat beside `tab` was placed `verdict` (`here`, `machine:<name>`, or the refusal).
    static func notePlace(_ tab: TabModel?, verdict: String) {
        places.append(.object(["at": .number(Date().timeIntervalSince1970), "tab": tab.map { .string($0.id) } ?? .null,
                               "kind": tab.map { .string(String(describing: $0.kind)) } ?? .null, "remote": remote(tab?.remote), "verdict": .string(verdict)]))
        places = Array(places.suffix(20))
    }

    static func method(_ services: AppServices) -> ControlMethod {
        .mainActor("debug.remote.origin") { [weak services] call in .value(services.map { read(call.params["pane"]?.stringValue, $0) } ?? .null) }
    }

    private static func read(_ paneID: String?, _ services: AppServices) -> JSON {
        var reply: [String: JSON] = [
            "home_session": services.machines.local.identity?.sessionID.map(JSON.string) ?? .null,
            "machines": .array(services.machines.ssh.map { .object(["name": .string($0.host.label), "session": $0.daemon.identity?.sessionID.map(JSON.string) ?? .null,
                                                                    "connected": .bool(ConnectedMachine($0.daemon) != nil)]) }),
            "places": .array(places),
        ]
        guard let paneID else { return .object(reply) }
        for daemon in [services.machines.local] + services.machines.ssh.map(\.daemon) {
            for workspace in daemon.store.workspaces {
                for pane in workspace.screens.flatMap(\.panes) where pane.id == paneID || pane.resourceID?.rawValue == paneID {
                    let origin: (TabModel) -> String = { tab in
                        switch services.remoteTerminals.origin(of: tab, home: daemon) {
                        case .home: "home"
                        case .machine(_, let name, _): "machine:\(name)"
                        case .notConnected(let name): "notConnected:\(name)"
                        case .unknown: "unknown"
                        }
                    }
                    let controller = services.paneController(for: pane)
                    reply["pane"] = .object([
                        "id": .string(pane.resourceID?.rawValue ?? pane.id), "daemon_local": .bool(daemon.isLocal),
                        "shown": .bool(controller != nil), "selected": controller?.selectedTab.map { .string($0.id) } ?? .null,
                        "default": pane.tabs.indices.contains(pane.defaultTabIndex) ? .string(pane.tabs[pane.defaultTabIndex].id) : .null,
                        "tabs": .array(pane.tabs.map { tab in
                            .object(["id": .string(tab.id), "resource": tab.resourceID.map { .string($0.rawValue) } ?? .null,
                                     "kind": .string(String(describing: tab.kind)), "remote": remote(tab.remote), "origin": .string(origin(tab))])
                        }),
                    ])
                    return .object(reply)
                }
            }
        }
        reply["pane"] = .string("no pane \(paneID)")
        return .object(reply)
    }

    private static func remote(_ ref: RemoteTerminalRef?) -> JSON {
        ref.map { JSON.object(["session": .string($0.sessionID), "id": .string($0.objectID), "name": .string($0.sessionName), "kind": .string(String(describing: $0.kind))]) } ?? .null
    }
}
#endif
