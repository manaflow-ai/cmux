import CmuxNextCloud
import Foundation

/// A passive read. Rust owns the plan aliases, allowances and effect of flipping the switch.
public nonisolated struct AgentPaneCloudHybridKeepCountRequest: Equatable, Sendable {
    static let method = "cloud.hybrid.keepCount"
    private let facts: Facts

    init?(method: String, params: [String: Any]?) {
        guard method == Self.method, let params,
              params.keys.allSatisfy({ ["plan", "kept", "on", "hoursUsed"].contains($0) }),
              JSONSerialization.isValidJSONObject(params),
              let data = try? JSONSerialization.data(withJSONObject: params),
              let facts = try? JSONDecoder().decode(Facts.self, from: data),
              (facts.hoursUsed ?? 0) >= 0 else { return nil }
        self.facts = facts
    }

    private struct Facts: Codable, Equatable, Sendable {
        let plan: String?
        let kept: UInt32
        let on: Bool
        let hoursUsed: Double?
    }

    @MainActor
    func reply() -> [String: Any] {
        guard let data = try? JSONEncoder().encode(facts) else { return AgentPaneModel.unsupported(Self.method) }
        return Self.reply(from: CloudStartCore().callData("cloud_hybrid_keep_count", data))
    }

    @MainActor
    static func reply(from data: Data?) -> [String: Any] {
        guard let data, let count = try? JSONDecoder().decode(Count.self, from: data),
              count.next.isValid,
              let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              ["plan", "hoursUsed", "hours", "window"].allSatisfy({ value[$0] != nil }) else {
            return AgentPaneModel.unsupported(method)
        }
        return AgentPaneReply.success(value)
    }

    private struct Count: Decodable {
        let plan: String?
        let kept: UInt32
        let slots: UInt32
        let hoursUsed: UInt32?
        let hours: UInt32?
        let window: Window?
        let hoursLow: Bool
        let next: Next

        enum Window: String, Decodable { case week, month }

        struct Next: Decodable {
            let `do`: String
            let slots: UInt32?
            let hours: UInt32?
            let after: UInt32?

            var isValid: Bool {
                switch self.do {
                case "startsTrial": slots != nil && hours != nil
                case "keeps", "frees": after != nil
                case "full", "hoursUsedUp": true
                default: false
                }
            }
        }
    }
}
