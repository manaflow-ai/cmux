public import CmuxNextDaemon
import Foundation

/// A forwarding envelope only. The shared web editor and Rust validate fields. `team` is the page's, never the
/// daemon's: environments are a team's (`/v1/cloud-environments` answers the bearer's team), so the app mints the
/// access token for it (the composer's folder menu lists the picked team's environments); none is the active team.
public nonisolated struct AgentPaneCloudEnvironmentRequest: Equatable, Sendable {
    public static let methods: Set<String> = [
        "cloud.environment.list", "cloud.environment.get", "cloud.environment.update", "cloud.environment.derive",
        "cloud.environment.create",
    ]
    public let action: String
    public let params: JSONValue
    public let team: String?

    init?(method: String, params: [String: Any]?) {
        var params = params ?? [:]
        let team = params.removeValue(forKey: "team")
        guard Self.methods.contains(method), let action = method.split(separator: ".").last,
              team == nil || (team as? String).map({ !$0.isEmpty }) == true,
              let data = try? JSONSerialization.data(withJSONObject: params),
              let params = try? JSONDecoder().decode(JSONValue.self, from: data) else { return nil }
        self.action = String(action)
        self.params = params
        self.team = team as? String
    }
}
