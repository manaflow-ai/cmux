/// Pure routing decision and canonical route-identity matching for acpmux peer chats.
public enum AgentPeerGitRoute: Equatable, Sendable {
    case local
    case remoteTree
    case peer(String)

    /// Local and Chief chats read locally unless mirrored from an acpmux `peer`; remote-tree chats
    /// read on their remote daemon (or fall back to `peer` if present), never this Mac's checkout.
    public static func resolve(hostKind: AgentPaneHostKind, peer: String?) -> Self {
        if hostKind == .remote { return .remoteTree }
        if hostKind != .chief, let peer, !peer.isEmpty { return .peer(peer) }
        return .local
    }

    /// Normalizes a canonical route hostname or machine identifier (lowercased, trimmed, trailing dot dropped).
    public static func normalizeIdentity(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.hasSuffix(".") ? String(trimmed.dropLast()) : trimmed
    }

    /// Returns the sole machine ID whose canonical route identities contain `peer`, or `nil` when
    /// zero or more than one distinct machine matches (failing closed on ambiguity).
    public static func uniqueMatch(peer: String, candidates: [(machineID: String, routeIdentities: [String])]) -> String? {
        let wanted = normalizeIdentity(peer)
        guard !wanted.isEmpty else { return nil }
        let matched = Set(candidates.compactMap { candidate in
            candidate.routeIdentities.contains { normalizeIdentity($0) == wanted } ? candidate.machineID : nil
        })
        return matched.count == 1 ? matched.first : nil
    }
}
