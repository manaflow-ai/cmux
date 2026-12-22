/// Pure routing decision for where an agent tab's git/diff reads execute.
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
}
