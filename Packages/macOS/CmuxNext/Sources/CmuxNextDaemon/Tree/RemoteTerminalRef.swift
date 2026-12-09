import Foundation

/// What a remote-object reference names on its session (`remote-object-tabs-v1`).
public enum RemoteObjectKind: String, Sendable, Hashable, Codable {
    /// A terminal (`remote-terminal` tab).
    case terminal
    /// A detached conversation (`detached-conversations-v1`), shown as a chat tab.
    case conversation
}

/// The one remote-object reference (`remote-terminal-tabs-v1`, `remote-object-tabs-v1`, plans/cmux-next/data-model.md
/// 1.2b): a tab in a home-session layout whose terminal or chat runs on another session. The home daemon stores the
/// reference like a frontend browser record and never attaches or spawns; the app attaches on the object's own session.
public struct RemoteTerminalRef: Sendable, Hashable, Codable {
    /// The object's session (`registry_id`, lowercase UUID).
    public var sessionID: String
    /// The object's id (32 lowercase hex) on that session: a terminal's host id, or a detached conversation's id.
    public var terminalID: TerminalID
    /// The session's display name when the tab was made (placeholder label).
    public var sessionName: String
    /// What `terminalID` names; old records and older daemons name a terminal.
    public var kind: RemoteObjectKind = .terminal

    public init(sessionID: String, terminalID: TerminalID, sessionName: String) {
        self.sessionID = sessionID.lowercased()
        self.terminalID = terminalID
        self.sessionName = sessionName
    }

    /// A reference to detached conversation `id` on session `sessionID`.
    public init(sessionID: String, conversationID id: TerminalID, sessionName: String) {
        self.init(sessionID: sessionID, terminalID: id, sessionName: sessionName)
        kind = .conversation
    }

    /// The object's id on the wire (`id`).
    public var objectID: String { terminalID.rawValue }

    /// The chat record a conversation reference shows as (``TabModel/agentSession``): its session's store is the
    /// chat's host, so the app attaches there; nil for a terminal.
    public var conversation: ConversationTabRef? {
        guard kind == .conversation else { return nil }
        return ConversationTabRef(agentSession: AgentSessionRef(host: "registry:" + sessionID, hostName: sessionName, session: nil, harness: nil))
    }

    enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case terminalID = "terminal_id"
        case sessionName = "session_name"
        case kind
        case id
    }

    /// Session ids compare lowercase (`DaemonIdentity.sessionID`). `id` is read first, `terminal_id` for older daemons.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decodeIfPresent(TerminalID.self, forKey: .id) ?? c.decode(TerminalID.self, forKey: .terminalID)
        self.init(sessionID: try c.decode(String.self, forKey: .sessionID), terminalID: id,
                  sessionName: try c.decodeIfPresent(String.self, forKey: .sessionName) ?? "")
        kind = (try? c.decodeIfPresent(RemoteObjectKind.self, forKey: .kind)) ?? .terminal
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(sessionID, forKey: .sessionID)
        try c.encode(terminalID, forKey: .terminalID)
        try c.encode(sessionName, forKey: .sessionName)
        try c.encode(kind, forKey: .kind)
    }
}
