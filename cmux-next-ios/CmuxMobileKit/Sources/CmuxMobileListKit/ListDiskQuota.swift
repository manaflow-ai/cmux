/// A list's share of the shared list disk cache (``ListDiskCache``; cmux-next-ios/docs/infinite-lists.md,
/// rule 7). The quotas add up to the cache's 200 MB total cap.
public enum ListDiskQuota: String, CaseIterable, Sendable, Hashable, Codable {
    /// Chief transcripts: rows read ahead. 64 MB.
    case chiefTranscripts
    /// Agent chat, subagent and Replay transcripts (the agent chat's turns spilled from memory). 48 MB.
    case agentTranscripts
    /// The Feed (its events spilled from memory). 24 MB.
    case feed
    /// Workspaces and session histories. 16 MB.
    case workspaces
    /// Rows a windowed list dropped from memory, for this run of the app only. 32 MB.
    case windowSpill
    /// Other lists. 16 MB.
    case other

    /// The most bytes this quota holds.
    public var capBytes: Int {
        switch self {
        case .chiefTranscripts: 64 << 20
        case .agentTranscripts: 48 << 20
        case .feed: 24 << 20
        case .workspaces: 16 << 20
        case .windowSpill: 32 << 20
        case .other: 16 << 20
        }
    }

    /// Whether the quota's data lives only for one run of the app: an earlier run's is deleted when
    /// the cache is first used.
    public var isPerRun: Bool { self == .windowSpill }
}
