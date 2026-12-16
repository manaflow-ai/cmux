public import CmuxNextCloud
public import Foundation

/// The keep-running count for Session Info (`cloud.hybrid.keepCount`). Rust owns the plan rules;
/// this request only validates the page's facts and converts the typed FFI answer to page JSON.
public nonisolated struct AgentPaneCloudHybridKeepCountRequest: Equatable, Sendable {
    public static let methods: Set<String> = ["cloud.hybrid.keepCount"]

    private let plan: String?
    private let kept: UInt32
    private let on: Bool

    private struct Input: Encodable {
        let plan: String?
        let kept: UInt32
        let on: Bool

        enum CodingKeys: String, CodingKey { case plan, kept, on }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            if let plan { try container.encode(plan, forKey: .plan) }
            try container.encode(kept, forKey: .kept)
            try container.encode(on, forKey: .on)
        }
    }

    private enum Plan: String, Decodable {
        case trial, intro, plus, pro, agents20, max
    }

    private enum Window: String, Decodable {
        case week, month
    }

    private enum Next: Decodable {
        case startsTrial(slots: UInt32, hours: UInt32)
        case keeps(after: UInt32)
        case full
        case hoursUsedUp
        case frees(after: UInt32)

        private enum CodingKeys: String, CodingKey { case `do`, slots, hours, after }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            switch try container.decode(String.self, forKey: .do) {
            case "startsTrial":
                self = .startsTrial(slots: try container.decode(UInt32.self, forKey: .slots), hours: try container.decode(UInt32.self, forKey: .hours))
            case "keeps":
                self = .keeps(after: try container.decode(UInt32.self, forKey: .after))
            case "full": self = .full
            case "hoursUsedUp": self = .hoursUsedUp
            case "frees":
                self = .frees(after: try container.decode(UInt32.self, forKey: .after))
            default:
                throw DecodingError.dataCorruptedError(forKey: .do, in: container, debugDescription: "unknown keep-count next action")
            }
        }
    }

    private struct Count: Decodable {
        let plan: Plan?
        let kept: UInt32
        let slots: UInt32
        let hoursUsed: UInt32?
        let hours: UInt32?
        let window: Window?
        let hoursLow: Bool
        let next: Next
    }

    /// The request for `method` and `params`, nil when the page breaks the contract.
    public init?(method: String, params: [String: Any]?) {
        guard Self.methods.contains(method), let params else { return nil }
        let keys = Set(params.keys)
        guard keys == ["kept", "on"] || keys == ["kept", "on", "plan"],
              let kept = Self.uint32(params["kept"]),
              let on = params["on"] as? Bool else { return nil }
        let plan: String?
        if keys.contains("plan") {
            guard let value = params["plan"] as? String, !value.isEmpty, value.utf8.count <= 128, !value.contains("\0") else { return nil }
            plan = value
        } else {
            plan = nil
        }
        self.plan = plan
        self.kept = kept
        self.on = on
    }

    private static func uint32(_ value: Any?) -> UInt32? {
        guard !(value is Bool), let number = value as? NSNumber else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double >= 0, double.rounded(.down) == double, double <= Double(UInt32.max) else { return nil }
        return UInt32(double)
    }

    var method: String { "cloud.hybrid.keepCount" }

    func reply() -> [String: Any] {
        guard let count = CloudStartCore().call("cloud_hybrid_keep_count", Input(plan: plan, kept: kept, on: on), as: Count.self) else {
            return AgentPaneReply.failure(code: "unsupported", message: "Unsupported agent pane request: \(method)")
        }
        var value: [String: Any] = [
            "plan": count.plan?.rawValue ?? NSNull(),
            "kept": count.kept,
            "slots": count.slots,
            "hoursUsed": count.hoursUsed ?? NSNull(),
            "hours": count.hours ?? NSNull(),
            "window": count.window?.rawValue ?? NSNull(),
            "hoursLow": count.hoursLow,
        ]
        switch count.next {
        case .startsTrial(let slots, let hours): value["next"] = ["do": "startsTrial", "slots": slots, "hours": hours]
        case .keeps(let after): value["next"] = ["do": "keeps", "after": after]
        case .full: value["next"] = ["do": "full"]
        case .hoursUsedUp: value["next"] = ["do": "hoursUsedUp"]
        case .frees(let after): value["next"] = ["do": "frees", "after": after]
        }
        return value
    }
}
