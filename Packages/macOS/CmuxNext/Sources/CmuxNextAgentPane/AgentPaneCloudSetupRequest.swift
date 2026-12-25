import CmuxNextCloud
import Foundation

/// Decode the Cloud picker's setup, readiness and connection requests with the same placement checks.
extension AgentPaneRequest {
    nonisolated static func cloudSetupRequest(_ method: String, params: [String: Any]?) -> AgentPaneRequest {
        let environment = params?["environment"] as? String
        guard params?["environment"] == nil || environment.map(CloudSetup.isConnectionID) == true else {
            return .unsupported(method)
        }
        let machine = (params?["machine"] as? String).flatMap { CloudSetup.isConnectionID($0) ? $0 : nil }
        // A readiness read ignores a stale machine. A request that changes a connection must never retarget it.
        if method == "cloud.setup.state" {
            return .cloudSetupState(machine: machine, environment: environment)
        }
        guard params?["machine"] == nil || machine != nil, let family = params?["family"] as? String else {
            return .unsupported(method)
        }
        switch method {
        case "cloud.connect":
            guard CloudSetup.isConnectionID(family) else { return .unsupported(method) }
            return .cloudConnect(family: family, machine: machine, environment: environment)
        case "cloud.setUp":
            // A start supplies its key. The picker supplies only the action and family, with optional placement.
            let key = params?["key"] as? String
            guard key.map({ UUID(uuidString: $0) != nil }) ?? (params?["key"] == nil),
                  let action = params?["action"] as? String, CloudSetup.Action(rawValue: action) != nil,
                  CloudSetup.isSetupFamily(family) else { return .unsupported(method) }
            return .cloudSetUp(key: key, action: action, family: family, machine: machine, environment: environment)
        default:
            return .unsupported(method)
        }
    }
}
