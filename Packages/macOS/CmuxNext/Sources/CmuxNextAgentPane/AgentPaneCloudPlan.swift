public import CmuxNextDaemon
import Foundation

/// Size metadata placeholder (Cloud VM sizes removed).
@MainActor public final class AgentPaneGitHubRepoSizes {
    private var sizes: [String: Int] = [:]
    public init() {}
    public func sizeKb(of repository: String) -> Int? { sizes[repository.lowercased()] }
}

extension AgentPaneCloudMachines {
    public struct Plan: Equatable, Sendable {
        public enum State: String, Sendable { case active, noPlan = "none", unknown }
        public var state: State
        public var id: String?
        public var maxSize: String?

        public static let unknown = Plan(state: .unknown)

        public init(state: State, id: String? = nil, maxSize: String? = nil) {
            (self.state, self.id, self.maxSize) = (state, id, maxSize)
        }

        public init(planGet reply: JSONValue?) {
            guard let state = reply?["plan_state"]?.stringValue.flatMap(State.init(rawValue:)) else {
                self = .unknown
                return
            }
            let id = reply?["plan_id"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
            self.init(state: state, id: state == .unknown ? nil : id,
                      maxSize: state == .active ? reply?["max_size"]?.stringValue : nil)
        }

        var reply: [String: Any] {
            ["state": state.rawValue, "id": id.map { $0 as Any } ?? NSNull(), "max_size": maxSize.map { $0 as Any } ?? NSNull()]
        }
    }
}

@MainActor public final class AgentPaneCloudPlanReads {
    public init() {}
    public func read(account: [String?]?, age: Duration = .seconds(60), now: ContinuousClock.Instant = .now,
                     _ get: () async throws -> JSONValue) async -> AgentPaneCloudMachines.Plan { .unknown }
    public func kept(account: [String?]?) -> AgentPaneCloudMachines.Plan? { nil }
    public func carrying(_ inventory: AgentPaneCloudMachines.Inventory, account: [String?]?) -> AgentPaneCloudMachines.Inventory { inventory }
    public func forget() {}
}

extension AgentPaneCloudMachines.Plan {
    public nonisolated static let offered = ["next_plus", "next_pro", "next_max"]
    public nonisolated static let subscribable: Set<String> = ["next_plus", "next_pro", "next_max", "pro", "max"]

    public nonisolated static func requiredDetails(_ teams: [String: Any]) -> [String: Any] {
        teams.merging(["plans": offered]) { _, plans in plans }
    }
}
