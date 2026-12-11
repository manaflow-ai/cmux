#if DEBUG || CMUX_BENCH_HOOKS
import CmuxNextControl
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextSettings
import Foundation

/// `debug.remote.origin` (DEBUG and bench builds): the computer each create beside a tab would take, read where the app
/// decides it (``RemoteTerminalService/origin(of:home:)``), and the last decisions of New Chat's placement
/// (``RemoteTerminalService/chatPlace(besides:home:)``). A proof script reads it at the moment of its New Chat, so
/// a chat that opens on this Mac beside another computer's tab shows why: no tab, another tab selected, or a tab
/// without its computer's reference.
///
/// Params: `pane` (a pane's resource id or key on any daemon; optional). Reply: `home_session`, `machines` (each
/// connected daemon's name and session), `pane` (its tabs with `kind`, `remote` and `origin`, the window's
/// `selected` tab and the record's `default` tab), and `places` (the last New Chat placements, newest last).
@MainActor
enum DebugRemoteOrigin {
    typealias JSON = CmuxNextSettings.JSONValue

    private static var places: [JSON] = []

    /// New Chat beside `tab` was placed `verdict` (`here`, `machine:<name>`, or the refusal).
    static func notePlace(_ tab: TabModel?, verdict: String) {
        places.append(.object(["at": .number(Date().timeIntervalSince1970), "tab": tab.map { .string($0.id) } ?? .null,
                               "kind": tab.map { .string(String(describing: $0.kind)) } ?? .null,
                               "remote": remote(tab?.remote), "verdict": .string(verdict)]))
        if places.count > 20 { places.removeFirst(places.count - 20) }
    }

    static func method(_ services: AppServices) -> ControlMethod {
        .mainActor("debug.remote.origin") { [weak services] call in
            guard let services else { return .value(.null) }
            return .value(read(call.params["pane"]?.stringValue, services))
        }
    }

    private static func read(_ paneID: String?, _ services: AppServices) -> JSON {
        let daemons = [services.machines.local] + services.machines.ssh.map(\.daemon)
        var reply: [String: JSON] = [
            "home_session": services.machines.local.identity?.sessionID.map(JSON.string) ?? .null,
            "machines": .array(services.machines.ssh.map { session in
                .object(["name": .string(session.host.label), "session": session.daemon.identity?.sessionID.map(JSON.string) ?? .null,
                         "connected": .bool(ConnectedMachine(session.daemon) != nil)])
            }),
            "places": .array(places),
        ]
        guard let paneID else { return .object(reply) }
        for daemon in daemons {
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
                        "shown": .bool(controller != nil),
                        "selected": controller?.selectedTab.map { .string($0.id) } ?? .null,
                        "default": pane.tabs.indices.contains(pane.defaultTabIndex) ? .string(pane.tabs[pane.defaultTabIndex].id) : .null,
                        "tabs": .array(pane.tabs.map { tab in
                            .object(["id": .string(tab.id), "resource": tab.resourceID.map { .string($0.rawValue) } ?? .null,
                                     "kind": .string(String(describing: tab.kind)), "remote": remote(tab.remote),
                                     "origin": .string(origin(tab))])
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
        guard let ref else { return .null }
        return .object(["session": .string(ref.sessionID), "id": .string(ref.objectID), "name": .string(ref.sessionName),
                        "kind": .string(String(describing: ref.kind))])
    }
}
#endif
