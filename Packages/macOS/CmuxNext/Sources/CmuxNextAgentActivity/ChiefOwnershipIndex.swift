/// A lane's Chief ownership pair (its `mux.children` key and participant), on this Mac only.
struct ChiefOwnership: Equatable {
    let key: String
    let chief: String

    init?(_ lane: AgentActivityLane?) {
        guard let lane, lane.peer == nil, let key = lane.chiefChildren, let chief = lane.chiefParticipant else { return nil }
        self.key = key
        self.chief = chief
    }
}

/// Chief child-owner keys to the local sessions holding each participant identity, for ``AgentLaneStore/chiefParticipants``.
/// Updating one session touches only the keys it left and entered instead of copying every lane in the store.
struct ChiefOwnershipIndex {
    private var owners: [String: [String: String]] = [:]

    init() {}

    init(_ lanes: [String: AgentActivityLane]) {
        for (session, lane) in lanes { insert(session, lane) }
    }

    mutating func insert(_ session: String, _ lane: AgentActivityLane) {
        guard let ownership = ChiefOwnership(lane) else { return }
        owners[ownership.key, default: [:]][session] = ownership.chief
    }

    var participants: [String: String] {
        var result: [String: String] = [:]
        result.reserveCapacity(owners.count)
        for (key, sessions) in owners {
            if let chief = sessions.values.first { result[key] = chief }
        }
        return result
    }

    /// Resolves `key`, keeping `current` if a session still owns it to avoid unnecessary churn across shared keys.
    func participant(for key: String, keeping current: String?) -> String? {
        guard let sessions = owners[key] else { return nil }
        if let current, sessions.values.contains(current) { return current }
        return sessions.values.first
    }

    /// Moves `session` from `old` to `new`; returns the 0-2 child-owner keys whose owners changed.
    mutating func move(_ session: String, from old: ChiefOwnership?, to new: ChiefOwnership?) -> (String?, String?) {
        if let old {
            owners[old.key]?[session] = nil
            if owners[old.key]?.isEmpty == true { owners[old.key] = nil }
        }
        if let new {
            owners[new.key, default: [:]][session] = new.chief
        }
        if old?.key == new?.key { return (old?.key, nil) }
        return (old?.key, new?.key)
    }
}
