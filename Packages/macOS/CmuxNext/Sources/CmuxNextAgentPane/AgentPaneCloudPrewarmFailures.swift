/// When each machine's last typing-prewarm resume failed, and when its last start was asked, for
/// `cloud_handler_prewarm`'s `sinceFailureMs` and `sinceAttemptMs`.
@MainActor
public final class AgentPaneCloudPrewarmFailures {
    private var at: [String: ContinuousClock.Instant] = [:]
    private var asked: [String: ContinuousClock.Instant] = [:]
    public init() {}
    public func failed(_ id: String) { at[id] = .now }
    public func clear(_ id: String) { at[id] = nil }
    public func attempted(_ id: String) { asked[id] = .now }
    public func sinceFailureMs(_ id: String) -> Int? { Self.ms(since: at[id]) }
    public func sinceAttemptMs(_ id: String) -> Int? { Self.ms(since: asked[id]) }
    private static func ms(since start: ContinuousClock.Instant?) -> Int? {
        guard let start else { return nil }
        let d = start.duration(to: .now)
        return Int(d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000)
    }
}
