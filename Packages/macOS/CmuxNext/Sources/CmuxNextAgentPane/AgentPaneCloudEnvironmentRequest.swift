public import CmuxNextDaemon
import Foundation

/// A forwarding envelope only. The shared web editor and Rust validate fields.
public nonisolated struct AgentPaneCloudEnvironmentRequest: Equatable, Sendable {
    public static let methods: Set<String> = [
        "cloud.environment.list", "cloud.environment.get", "cloud.environment.update", "cloud.environment.derive",
        "cloud.environment.create", "cloud.environment.selectTeam",
    ]
    public let action: String
    public let team: String?
    public let params: JSONValue

    /// Nil for a method outside ``methods`` or params that are not JSON (the composer, Settings > Cloud Environments).
    public init?(method: String, params: [String: Any]?) {
        guard Self.methods.contains(method), let action = method.split(separator: ".").last else { return nil }
        var fields = params ?? [:]
        let team = fields.removeValue(forKey: "team")
        guard team == nil || team is String,
              let data = try? JSONSerialization.data(withJSONObject: fields),
              let params = try? JSONDecoder().decode(JSONValue.self, from: data) else { return nil }
        if action == "selectTeam" {
            guard let id = team as? String, !id.isEmpty, id.utf8.count <= 128, fields.isEmpty else { return nil }
        }
        self.action = String(action)
        self.team = team as? String
        self.params = params
    }
}
