import Foundation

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
    /// zero or more than one registered machine matches (failing closed on ambiguity).
    public static func uniqueMatch(peer: String, candidates: [(machineID: String, routeIdentities: [String])]) -> String? {
        let wanted = normalizeIdentity(peer)
        guard !wanted.isEmpty else { return nil }
        let matched = candidates.filter { candidate in
            candidate.routeIdentities.contains { normalizeIdentity($0) == wanted }
        }
        return matched.count == 1 ? matched[0].machineID : nil
    }
}

/// Whether a tab's shell/filesystem belongs to this Mac, a resolved remote daemon, or an
/// unresolved remote/peer target (callers must fail closed, never falling back to local disk or `~`).
public enum PeerTabMachineResolution<Daemon> {
    case local
    case remote(Daemon)
    case unresolvedRemote
}

extension AgentPeerGitRoute {
    /// Resolves a tab's owning daemon from its route decision, failing closed on missing remote/peer daemons.
    public static func resolveMachine<Daemon>(
        hostKind: AgentPaneHostKind,
        peer: String?,
        listedIsLocal: Bool,
        listed: Daemon,
        agentDaemon: () -> Daemon?,
        peerDaemon: (String) -> Daemon?
    ) -> PeerTabMachineResolution<Daemon> {
        switch resolve(hostKind: hostKind, peer: peer) {
        case .local: return listedIsLocal ? .local : .remote(listed)
        case .remoteTree:
            if let daemon = agentDaemon() ?? peer.flatMap(peerDaemon) ?? (listedIsLocal ? nil : listed) {
                return .remote(daemon)
            }
            return .unresolvedRemote
        case .peer(let name):
            guard let daemon = peerDaemon(name) else { return .unresolvedRemote }
            return .remote(daemon)
        }
    }
}
