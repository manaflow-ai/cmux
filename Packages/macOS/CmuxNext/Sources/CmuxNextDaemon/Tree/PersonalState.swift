import Foundation

/// The user's personal state, served only by the home session
/// (`list-personal`, `profiles-v1`; plans/cmux-next/data-model.md 1.2c and
/// 3.3): the session registry, rooms with their follows and pins, personal
/// workspace groups, and per-workspace order, group, browser profile and
/// theme. Remote daemons never hold it.
public struct PersonalState: Sendable, Hashable, Decodable {
    public var revision: UInt64
    public var sessions: [SessionRecord]
    /// Rooms (the wire calls them profiles), in order.
    public var profiles: [ProfileSnapshot]
    public var pins: [WorkspacePin]
    public var groups: [WorkspaceGroupSnapshot]
    public var workspaces: [PersonalWorkspace]
    /// Per-terminal themes (`personal-terminals-v1`; empty on older daemons).
    public var terminals: [PersonalTerminal]
    /// Browser profile records (`browser-profiles-v1`), in order; empty on
    /// an older daemon.
    public var browserProfiles: [BrowserProfileSnapshot] = []
    /// The cmux Cloud machine of each workspace that has one (`personal-workspace-machine-v1`),
    /// by workspace key; empty on an older daemon.
    public var workspaceMachines: [WorkspaceMachineRecord] = []

    public init(revision: UInt64 = 0, sessions: [SessionRecord] = [], profiles: [ProfileSnapshot] = [], pins: [WorkspacePin] = [],
                groups: [WorkspaceGroupSnapshot] = [], workspaces: [PersonalWorkspace] = [], terminals: [PersonalTerminal] = []) {
        self.revision = revision
        self.sessions = sessions
        self.profiles = profiles
        self.pins = pins
        self.groups = groups
        self.workspaces = workspaces
        self.terminals = terminals
    }

    enum CodingKeys: String, CodingKey {
        case sessions, profiles, pins, groups, workspaces, terminals
        case revision = "personal_revision"
        case browserProfiles = "browser_profiles"
        case workspaceMachines = "workspace_machines"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        revision = try c.decodeIfPresent(UInt64.self, forKey: .revision) ?? 0
        sessions = try c.decodeIfPresent([SessionRecord].self, forKey: .sessions) ?? []
        profiles = try c.decodeIfPresent([ProfileSnapshot].self, forKey: .profiles) ?? []
        pins = try c.decodeIfPresent([WorkspacePin].self, forKey: .pins) ?? []
        groups = try c.decodeIfPresent([WorkspaceGroupSnapshot].self, forKey: .groups) ?? []
        workspaces = try c.decodeIfPresent([PersonalWorkspace].self, forKey: .workspaces) ?? []
        terminals = try c.decodeIfPresent([PersonalTerminal].self, forKey: .terminals) ?? []
        browserProfiles = try c.decodeIfPresent([BrowserProfileSnapshot].self, forKey: .browserProfiles) ?? []
        workspaceMachines = try c.decodeIfPresent([WorkspaceMachineRecord].self, forKey: .workspaceMachines) ?? []
    }
}

/// One known session (a cmux-tui daemon) in the home session registry.
public struct SessionRecord: Sendable, Hashable, Decodable, Identifiable {
    /// The session's `registry_id`.
    public var id: String
    public var machineName: String?
    public var sessionName: String?
    /// How to reconnect (`{"kind":"local"}`, `{"kind":"cloud","machine":…}`); never secrets.
    public var transport: JSONValue?
    public var lastSeenMs: UInt64?
    public var capabilities: [String]
    /// Its shared groups and order were copied into personal rows.
    public var migrated: Bool
    /// The machine's icon (`session-icon-v1`): an emoji, an SF Symbol name or
    /// a stored asset of the home daemon; nil for none (and on older daemons).
    /// Set only by `set-session-icon`.
    public var icon: String?

    public init(id: String, machineName: String? = nil, sessionName: String? = nil, transport: JSONValue? = nil,
                lastSeenMs: UInt64? = nil, capabilities: [String] = [], migrated: Bool = false, icon: String? = nil) {
        self.id = id
        self.machineName = machineName
        self.sessionName = sessionName
        self.transport = transport
        self.lastSeenMs = lastSeenMs
        self.capabilities = capabilities
        self.migrated = migrated
        self.icon = icon
    }

    enum CodingKeys: String, CodingKey {
        case transport, capabilities, migrated, icon
        case id = "session_id"
        case machineName = "machine_name"
        case sessionName = "session_name"
        case lastSeenMs = "last_seen_ms"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        machineName = try c.decodeIfPresent(String.self, forKey: .machineName)
        sessionName = try c.decodeIfPresent(String.self, forKey: .sessionName)
        transport = try c.decodeIfPresent(JSONValue.self, forKey: .transport)
        lastSeenMs = try c.decodeIfPresent(UInt64.self, forKey: .lastSeenMs)
        capabilities = try c.decodeIfPresent([String].self, forKey: .capabilities) ?? []
        migrated = try c.decodeIfPresent(Bool.self, forKey: .migrated) ?? false
        icon = try c.decodeIfPresent(String.self, forKey: .icon)
    }
}
