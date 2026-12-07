import CmuxNextCompat

/// The store's keyed row changes (``WorkspaceRowChanges``). A lane write names its session (the acpmux session id
/// the lanes are keyed by, a chat tab's `agentSession.session`), so only the workspaces showing that chat map again.
extension AgentLaneStore {
    /// The watch delivered its page (``live`` went up) with `listed` sessions; `gap` are the ones it listed when it
    /// went down, nil before its first page.
    ///
    /// Going down names nothing: through the gap a row keeps or leaves its workspace by the sessions listed then
    /// (``beforeGap``), which are the ones it read as live until that moment. Coming back, the rows that judged by
    /// the gap judge by the lanes again, so only a session that the gap had and the page has not, or the reverse,
    /// can change a row. Before the first page every row stays, whatever its tabs; from the first page a workspace
    /// whose tabs are all this Mac's chats stays only while one of them has a lane, and the ones that leave are the
    /// ones whose sessions have no lane here: the store cannot name them, so the first page of a run says all.
    func wentLive(after gap: Set<String>?, listing listed: some Collection<String>) {
        guard let gap else { return rows.changedAll("AgentLaneStore.live") }
        rows.batch { for session in gap.symmetricDifference(listed) { rows.changed(session: session) } }
    }
}

/// The sessions of this Mac whose row reads something of the store through a key that is not its own session: the
/// Chief that owns it, by its lane's `parent` (``AgentLaneStore/chiefParticipants``), and the pull request answers
/// it asks for, by its folder and the pull request URLs it opened. Kept with every lane write, so a change of one
/// Chief entry or one answer names its sessions without a pass over the lanes.
nonisolated struct LaneRowIndex {
    private var children: [String: Set<String>] = [:]
    private var asking: [String: Set<String>] = [:]

    func children(of parent: String) -> Set<String> { children[parent] ?? [] }
    func sessions(asking key: String) -> Set<String> { asking[key] ?? [] }

    /// `session`'s lane was `old` and is `new` (nil: none). A mirrored peer's lane is no row's of this Mac.
    mutating func move(_ session: String, from old: AgentActivityLane?, to new: AgentActivityLane?) {
        let (old, new) = (old.flatMap { $0.peer == nil ? $0 : nil }, new.flatMap { $0.peer == nil ? $0 : nil })
        // A step of the session's output moves none of its keys.
        guard old?.parent != new?.parent || old?.cwd != new?.cwd || old?.pullRequests != new?.pullRequests else { return }
        if let parent = old?.parent { Self.remove(session, from: &children, at: parent) }
        for key in Self.asks(old) { Self.remove(session, from: &asking, at: key) }
        if let parent = new?.parent { children[parent, default: []].insert(session) }
        for key in Self.asks(new) { asking[key, default: []].insert(session) }
    }

    private static func asks(_ lane: AgentActivityLane?) -> [String] {
        guard let lane else { return [] }
        return (lane.cwd.map { [$0] } ?? []) + lane.pullRequests
    }

    private static func remove(_ session: String, from index: inout [String: Set<String>], at key: String) {
        index[key]?.remove(session)
        if index[key]?.isEmpty == true { index[key] = nil }
    }
}
