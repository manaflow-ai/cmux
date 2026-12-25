import Foundation
import CmuxNextCompat

/// The personal window-state document.
public struct WindowStateDocument: Codable, Sendable, Hashable {
    public static let schemaVersion: UInt32 = 1

    /// A persisted projection must never be turned into an empty document when it cannot be
    /// decoded.  The launch restore uses this distinction to keep the existing Dock state safe.
    public enum PersistenceError: Error, Sendable, Equatable {
        case unsupportedSchema(UInt32)
        case missingProjection
        case malformedProjection(String)
    }
    public var windows: [WindowRecord]
    /// Sidebar group collapse state (group key -> collapsed).
    public var collapsedGroups: [String: Bool]
    /// Agent chat tabs an older build recorded per pane (pane key -> tabs, in strip order). Agent
    /// tabs are store tabs now (cmux-tui/spec/commands.md, new-conversation-tab): the app imports these once
    /// into the store and empties the field; it is written only while it holds records.
    public var legacyAgentTabs: [String: [AgentTabRecord]]
    /// The front window's frame (and display) at the last save. `prune(liveWorkspaces:)` keeps it
    /// after the records are gone (their workspaces ended at quit, or the last window closed), so
    /// the next launch's first window still opens there (#25568).
    public var lastFrame: WindowFrame?
    public var lastDisplay: String?
    /// The instance of each space a separate window made (space id -> instance id, `SpaceInstances`); a space it does
    /// not name is in the main instance. Frontend-local, as the windows are.
    public var spaceInstances: [String: String] = [:]

    public init(windows: [WindowRecord] = [], collapsedGroups: [String: Bool] = [:],
                legacyAgentTabs: [String: [AgentTabRecord]] = [:]) {
        self.windows = windows
        self.collapsedGroups = collapsedGroups
        self.legacyAgentTabs = legacyAgentTabs
    }

    enum CodingKeys: String, CodingKey {
        case windows
        case collapsedGroups = "collapsed_groups"
        case legacyAgentTabs = "agent_tabs"
        case lastFrame = "last_frame"
        case lastDisplay = "last_display"
        case spaceInstances = "space_instances"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        windows = try c.decodeIfPresent([WindowRecord].self, forKey: .windows) ?? []
        collapsedGroups = try c.decodeIfPresent([String: Bool].self, forKey: .collapsedGroups) ?? [:]
        legacyAgentTabs = try c.decodeIfPresent([String: [AgentTabRecord]].self, forKey: .legacyAgentTabs) ?? [:]
        lastFrame = try c.decodeIfPresent(WindowFrame.self, forKey: .lastFrame)
        lastDisplay = try c.decodeIfPresent(String.self, forKey: .lastDisplay)
        spaceInstances = try c.decodeIfPresent([String: String].self, forKey: .spaceInstances) ?? [:]
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(windows, forKey: .windows)
        try c.encode(collapsedGroups, forKey: .collapsedGroups)
        if !legacyAgentTabs.isEmpty { try c.encode(legacyAgentTabs, forKey: .legacyAgentTabs) }
        try c.encodeIfPresent(lastFrame, forKey: .lastFrame)
        try c.encodeIfPresent(lastDisplay, forKey: .lastDisplay)
        if !spaceInstances.isEmpty { try c.encode(spaceInstances, forKey: .spaceInstances) }
    }

    /// The machine each saved workspace was last seen on, when not this Mac (workspace key ->
    /// machine id): every record's `workspace_machines`, then `machine` for the workspace a record
    /// from an older build showed. The first record to name a workspace wins.
    public var workspaceMachines: [String: String] {
        var machines: [String: String] = [:]
        for window in windows { machines.merge(window.workspaceMachines) { kept, _ in kept } }
        for window in windows {
            if let shown = window.workspaceKey?.rawValue, let machine = window.machine, machines[shown] == nil { machines[shown] = machine }
        }
        return machines
    }

    /// Replaces or appends one window by id.
    public mutating func upsert(_ window: WindowRecord) {
        if !windows.modifyFirst(where: { $0.id == window.id }, { $0 = window }) {
            windows.append(window)
        }
    }

    /// Drops workspaces that no longer exist from every window, then every
    /// window with none left. A window exists only while it holds a
    /// workspace, so a record that never listed one (the empty state of
    /// older builds, or another client's) is dropped too.
    public mutating func prune(liveWorkspaces: Set<WorkspaceKey>) {
        windows = windows.compactMap { window in
            var window = window
            window.workspaceKeys.removeAll { !liveWorkspaces.contains($0) }
            if let shown = window.workspaceKey, !liveWorkspaces.contains(shown) { window.workspaceKey = window.workspaceKeys.first }
            window.workspaceMachines = window.workspaceMachines.filter { liveWorkspaces.contains(WorkspaceKey(rawValue: $0.key)) }
            if let docks = window.docks {
                let kept = docks.filter { liveWorkspaces.contains($0.workspaceKey) }
                window.docks = kept.isEmpty ? nil : kept
            }
            if let stage = window.stageKey, !liveWorkspaces.contains(stage) { window.stageKey = nil }
            return window.workspaceKey == nil && window.workspaceKeys.isEmpty ? nil : window
        }
    }

    func jsonValue() throws -> JSONValue {
        try JSONCoders.decode(JSONValue.self, from: JSONCoders.encode(self))
    }

    init(jsonValue: JSONValue) throws {
        self = try JSONCoders.decode(WindowStateDocument.self, from: JSONCoders.encode(jsonValue))
    }

    /// Decodes a projection written by this or an older NEXT build.  Projection schemas are
    /// additive, so older versions are decoded by the current Codable migration defaults.  A
    /// newer schema is rejected and the caller must leave the saved projection untouched.
    public static func decodePersisted(storedSchemaVersion: UInt32, projection: JSONValue) throws -> Self {
        guard storedSchemaVersion <= schemaVersion else { throw PersistenceError.unsupportedSchema(storedSchemaVersion) }
        guard projection != .null else { throw PersistenceError.missingProjection }
        do {
            return try Self(jsonValue: projection)
        } catch {
            throw PersistenceError.malformedProjection(String(describing: error))
        }
    }
}

/// One agent chat tab an older build recorded: its client tab id and the acpmux session it
/// shows (nil for a new chat that had none yet). Read only by the one-time store import.
public struct AgentTabRecord: Codable, Sendable, Hashable {
    public var id: String
    public var session: String?

    public init(id: String, session: String?) {
        self.id = id
        self.session = session
    }
}
