#if DEBUG
package import CmuxNextDaemonService
package import CmuxNextSettings
package import Foundation

/// `debug.terminal.links` keys for links that open on the printing program's computer, so the live harness can check
/// a route, a port mark and the omnibar menu's switch without a pointer:
/// - `linkRoute: url` with `tab` (a layout tab id, else the focused pane's shown tab): where a Cmd-click on `url`
///   printed by that tab goes now (`plan` holder, bind or refuse, `machine`, `record`, `engine`, `reuses`,
///   `refusal`), opening nothing.
/// - `portMark: tab`: that tab's port mark (`port`, `url`), null for none.
/// - `useLocalhostOf: {tab, machine}`: the omnibar computer menu's pick for browser tab `tab` (a daemon machine id);
///   its page is made again in that machine's store. `switched` is its kept computer after, `home` for its tree's.
/// `debug.remote-localhost`'s `bound` lists each tab's kept computer (kept across relaunches), `plans` its store plan.
extension MachineLinks {
    package func debug(_ params: [String: JSONValue], focused: (holder: DaemonService, tab: String?)?,
                       shownURL: (String) -> URL?) -> [String: JSONValue] {
        var result: [String: JSONValue] = [:]
        if let url = params["linkRoute"]?.stringValue.flatMap(URL.init(string:)), let focused {
            let route = self.route(url, sourceTab: params["tab"]?.stringValue ?? focused.tab, holder: focused.holder, adopting: false)
            var fields: [String: JSONValue] = ["url": .string(route.url.absoluteString), "reuses": .bool(route.reuses),
                                               "machine": route.machine.map(JSONValue.string) ?? .null,
                                               "engine": route.engine.map(JSONValue.string) ?? .null]
            switch route.plan {
            case .holder(let record): (fields["plan"], fields["record"]) = (.string("holder"), record.map(JSONValue.string) ?? .null)
            case .bind(let machine): (fields["plan"], fields["machine"]) = (.string("bind"), .string(machine))
            case .refuse(let text): (fields["plan"], fields["refusal"]) = (.string("refuse"), .string(text))
            }
            result["linkRoute"] = .object(fields)
        }
        if let id = params["portMark"]?.stringValue {
            let mark = localhost.tab(id: id).flatMap(ports.mark(for:))
            result["portMark"] = mark.map { .object(["port": .number(Double($0.port)), "url": .string($0.url.absoluteString)]) } ?? .null
        }
        if let pick = params["useLocalhostOf"]?.objectValue, let tab = pick["tab"]?.stringValue, let machine = pick["machine"]?.stringValue {
            switchTab(tab, to: machine, url: shownURL(tab))
            result["switched"] = .string(localhost.boundMachine(ofTab: tab) ?? "home")
        }
        return result
    }
}
#endif
