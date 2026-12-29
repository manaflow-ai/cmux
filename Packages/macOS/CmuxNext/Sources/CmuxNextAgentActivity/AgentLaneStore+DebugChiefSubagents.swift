#if DEBUG || CMUX_BENCH_HOOKS
public import Foundation

extension AgentLaneStore {
    /// DEBUG ONLY: one fixture Chief subagent (`debug.chief.subagent_fixture`).
    public nonisolated struct DebugChiefSubagent: Decodable, Sendable {
        public var title: String?
        public var state: String?
        public var harness: String?
    }

    private nonisolated struct DebugChiefSubagents: Decodable, Sendable { var subagents: [DebugChiefSubagent] }

    private static let debugChiefSubagentPrefix = "debug-chief-sub-"

    /// Decodes fixture subagents off the main actor.
    @concurrent nonisolated public static func decodeDebugChiefSubagents(json: Data) async throws -> [DebugChiefSubagent] {
        try JSONDecoder().decode(DebugChiefSubagents.self, from: json).subagents
    }

    /// Decodes `json` off the main actor and applies the fixture subagents to `store`, returning the count or `-1`.
    public nonisolated static func applyDebugChiefSubagents(json: Data, to store: AgentLaneStore) async -> Double {
        guard let entries = try? await decodeDebugChiefSubagents(json: json) else { return -1 }
        return Double(await store.applyDebugChiefSubagents(entries))
    }

    /// DEBUG ONLY. `debug.chief.subagent_fixture` {subagents: [{title, state?, harness?}]}:
    /// puts that many fixture subagents in this store (the Chief's, ``chief``), which draw as the indented rows under
    /// the sidebar's top Chief row, so a capture shows them with no Chief subagent running on the Mac.
    ///
    /// `state` is working (the default), input, idle, failed or lost. `subagents: []` removes them. Only the
    /// fixture's own lanes change; the real ones stay as the watch wrote them.
    /// - Parameter entries: decoded fixture subagents.
    /// - Returns: the number of fixture subagents now in the store.
    @discardableResult
    public func applyDebugChiefSubagents(_ entries: [DebugChiefSubagent]) -> Int {
        var next = lanes.filter { !$0.key.hasPrefix(Self.debugChiefSubagentPrefix) }
        for (index, entry) in entries.enumerated() {
            let number = index + 1
            let id = Self.debugChiefSubagentPrefix + String(number)
            next[id] = AgentActivityLane(id: id, name: "optchat-sub-debug000-a\(number)",
                                         title: entry.title ?? "Subagent \(number)", peer: nil,
                                         parent: "optchat-chief:debug000",
                                         state: entry.state.flatMap(AgentActivityLane.State.init(rawValue:)) ?? .working,
                                         since: Date(), error: nil, harness: entry.harness ?? "claude")
        }
        lanes = next
        return entries.count
    }
}
#endif
