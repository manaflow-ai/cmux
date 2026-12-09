public import CmuxNextSettings
import Foundation

extension RemoteLocalhostService {
    /// `debug.host_open.attend {machine, terminal | tab}` (tagged DEV builds; the App registers it): marks that
    /// terminal's tab of computer `machine` (an App machine id) as typed in now, as the person's key would.
    /// `{"attended": false}` when a param is missing, the app follows no such computer, or no tab shows the terminal.
    public func hostOpenDebugAttend(_ params: [String: JSONValue]) -> JSONValue {
        guard let machine = params["machine"]?.stringValue else { return .object(["attended": .bool(false)]) }
        let marked = hostOpens.attend(machineID: machine, terminal: params["terminal"]?.stringValue, tab: params["tab"]?.stringValue)
        return .object(["attended": .bool(marked)])
    }

    /// `debug.host_open.state {limit}` (tagged DEV builds): the computers followed and the last `limit` (default 10,
    /// at most 32) requests, oldest first: machine, terminal, the page's host and port (never the URL), the rule's
    /// action and reason, and the outcome (`opened`, `not-opened`, `held`, `refused`, `no-rule`).
    public func hostOpenDebugState(_ params: [String: JSONValue]) -> JSONValue {
        let limit = max(0, min(HostURLOpens.maxRecords, params["limit"]?.intValue ?? 10))
        let now = ContinuousClock.now
        let requests: [JSONValue] = hostOpens.records.suffix(limit).map { record in
            var row: [String: JSONValue] = [
                "secondsAgo": .number((now - record.at) / .seconds(1)),
                "machine": .string(record.machine), "terminal": .string(record.terminal),
            ]
            row["host"] = record.host.map(JSONValue.string)
            row["port"] = record.port.map { .number(Double($0)) }
            row["action"] = record.action.map(JSONValue.string)
            row["reason"] = record.reason.map(JSONValue.string)
            row["outcome"] = record.outcome.map(JSONValue.string)
            return .object(row)
        }
        return .object(["machines": .array(hostOpens.followedMachines.map(JSONValue.string)), "requests": .array(requests)])
    }
}
