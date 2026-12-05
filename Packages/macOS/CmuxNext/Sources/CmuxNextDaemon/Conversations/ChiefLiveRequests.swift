import Foundation

extension ConversationClient {
    /// The `run.live` snapshot of `conversation`; nil from a daemon without `chief-live-v1`.
    public func live(_ conversation: String) async throws -> ChiefLiveFrame? {
        guard await connection.identity?.supports(DaemonCapability.chiefLive.rawValue) == true else { return nil }
        return try await connection.request(ConversationLiveRequest(conversation: conversation))
    }
}

/// The steps of one run (`conversation-run`, `cloud-conversation-run`): Home reads the
/// talk steps' text to show reply segments a live buffer already freed (a mid-run join).
public struct ConversationRunRows: Decodable, Sendable, Hashable {
    public struct Step: Decodable, Sendable, Hashable {
        public var id: String
        public var kind: String
        public var text: String?
        public var tool: ConversationRunTool?
        public var status: String?
        /// The step's actual first-write timestamp, in milliseconds since the epoch.
        public var at: Double?
        /// The row's text was cut (32 KiB): not the step's whole text.
        public var truncated: Bool?
        /// Local: the step's write revision; Cloud: its place.
        public var rev: UInt64?
        public var seq: UInt64?
    }

    public var steps: [Step]
    public var hasMore: Bool?

    private enum CodingKeys: String, CodingKey {
        case steps
        case hasMore = "has_more"
    }
}

extension ConversationClient {
    /// Every step of `run` (pages read on while `has_more`, stopping on cancellation or a non-advancing cursor); nil from a daemon without `conversation-runs-v1`.
    public func runRows(_ conversation: String, run: String) async throws -> ConversationRunRows? {
        guard await connection.identity?.supports(DaemonCapability.conversationRuns.rawValue) == true else { return nil }
        var all = try await connection.request(ConversationRunRequest(conversation: conversation, run: run))
        var cursor: UInt64 = 0
        while all.hasMore == true, !Task.isCancelled, let last = all.steps.compactMap(\.rev).max(), last > cursor {
            cursor = last
            let next = try await connection.request(ConversationRunRequest(conversation: conversation, run: run, afterRev: last))
            all.steps += next.steps
            all.hasMore = next.hasMore
        }
        return all
    }
}
