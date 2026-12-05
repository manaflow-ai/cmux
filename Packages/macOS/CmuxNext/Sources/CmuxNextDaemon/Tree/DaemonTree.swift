import Foundation

// Wire types for `list-workspaces` and the tree delta `entity` payloads.
// Shapes follow the serializer (`cmux-tui/crates/cmux-tui-core/src/server.rs`
// workspace_json / screen_json / pane_json), which is richer than the prose
// spec. Every field the GUI can live without decodes leniently so a newer
// daemon never breaks an older app.
//
// Fields gated by `workspace-groups-v1`, `workspace-metadata-v1`,
// `tab-metadata-v1`, `frontend-browser-tabs-v1`, `notification-ack-v1`, and
// `tab-groups-v1` are additive protocol 12 fields (cmux-tui PR 15518,
// cmux-tui/spec/commands.md); older daemons omit them and they decode as
// nil/false/empty.

/// `list-workspaces` result.
public struct DaemonTree: Sendable, Hashable, Decodable {
    public var generation: DaemonGeneration?
    public var registryID: String?
    /// Ordered workspace registry revision. Missing means 0 (old servers).
    public var workspaceRevision: UInt64
    public var paneRevision: UInt64?
    public var terminalRevision: UInt64?
    public var workspaces: [WorkspaceSnapshot]
    /// Ordered sidebar groups (`workspace-groups-v1`).
    public var groups: [WorkspaceGroupSnapshot]
    /// Personal state (`profiles-v1`, home session only). Not part of
    /// `list-workspaces`: `DaemonConnection.snapshot()` fills it from
    /// `list-personal`; nil on a daemon without it.
    public var personal: PersonalState?
    /// Session-wide saved tab groups (`saved-tab-groups-v1`). Not part of
    /// `list-workspaces`: `DaemonConnection.snapshot()` fills it from
    /// `list-saved-tab-groups`.
    public var savedTabGroups: [SavedTabGroupSnapshot]

    public init(
        generation: DaemonGeneration? = nil,
        registryID: String? = nil,
        workspaceRevision: UInt64 = 0,
        paneRevision: UInt64? = nil,
        terminalRevision: UInt64? = nil,
        workspaces: [WorkspaceSnapshot] = [],
        groups: [WorkspaceGroupSnapshot] = [],
        savedTabGroups: [SavedTabGroupSnapshot] = []
    ) {
        self.generation = generation
        self.registryID = registryID
        self.workspaceRevision = workspaceRevision
        self.paneRevision = paneRevision
        self.terminalRevision = terminalRevision
        self.workspaces = workspaces
        self.groups = groups
        self.personal = nil
        self.savedTabGroups = savedTabGroups
    }

    enum CodingKeys: String, CodingKey {
        case generation
        case registryID = "registry_id"
        case workspaceRevision = "workspace_revision"
        case paneRevision = "pane_revision"
        case terminalRevision = "terminal_revision"
        case workspaces
        case groups
        case savedTabGroups = "saved_tab_groups"
    }

    private struct ScreenRevisionShell: Decodable {
        var layoutRevision: UInt64?
        enum CodingKeys: String, CodingKey { case layoutRevision = "layout_revision" }
    }
    private struct WorkspaceRevisionShell: Decodable {
        var screens: [ScreenRevisionShell]?
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        generation = try c.decodeIfPresent(DaemonGeneration.self, forKey: .generation)
        registryID = try c.decodeIfPresent(String.self, forKey: .registryID)
        workspaceRevision = try c.decodeIfPresent(UInt64.self, forKey: .workspaceRevision) ?? 0
        paneRevision = try c.decodeIfPresent(UInt64.self, forKey: .paneRevision)
        terminalRevision = try c.decodeIfPresent(UInt64.self, forKey: .terminalRevision)
        var decodedWorkspaces = try c.decodeIfPresent([WorkspaceSnapshot].self, forKey: .workspaces) ?? []
        if let shells = try? c.decodeIfPresent([WorkspaceRevisionShell].self, forKey: .workspaces) {
            decodedWorkspaces = decodedWorkspaces.enumerated().map { wIndex, workspace in
                guard let screenShells = shells.dropFirst(wIndex).first?.screens else { return workspace }
                var copy = workspace
                copy.screens = copy.screens.enumerated().map { sIndex, screen in
                    var updated = screen
                    updated.layoutRevision = screenShells.dropFirst(sIndex).first?.layoutRevision
                    return updated
                }
                return copy
            }
        }
        workspaces = decodedWorkspaces
        groups = try c.decodeIfPresent([WorkspaceGroupSnapshot].self, forKey: .groups) ?? []
        savedTabGroups = try c.decodeIfPresent([SavedTabGroupSnapshot].self, forKey: .savedTabGroups) ?? []
        personal = nil
    }
}

extension DaemonTree {
    /// Sets each saved record's `openGroup` from the live group whose
    /// `savedID` names it.
    public mutating func linkSavedTabGroups() {
        var open: [SavedTabGroupID: TabGroupID] = [:]
        for workspace in workspaces {
            for screen in workspace.screens {
                for pane in screen.panes {
                    for group in pane.tabGroups { if let saved = group.savedID { open[saved] = group.id } }
                }
            }
        }
        savedTabGroups = savedTabGroups.map { saved in
            var saved = saved
            saved.openGroup = open[saved.id]
            return saved
        }
    }
}

/// Sidebar section (`workspace-groups-v1`). Groups partition the one
/// workspace order: a section lists its workspaces in `workspaces` order.
public struct WorkspaceGroupSnapshot: Sendable, Hashable, Decodable, Identifiable {
    public var id: WorkspaceGroupID
    public var name: String
    /// Palette token or `#RRGGBB[AA]`.
    public var color: String?
    /// Shared (not per-window) collapsed state.
    public var collapsed: Bool
    public var index: Int
    /// Room of a personal group (`list-personal`); nil for shared groups.
    public var profile: ProfileID?
    /// The personal row index the group shows right before
    /// (`personal-mixed-order-v1`); nil after every loose workspace.
    public var topIndex: Int?
    /// The group's icon (`workspace-group-icon-v1`): one emoji or an SF
    /// Symbol name, the shared icon string; nil is none.
    public var icon: String?
    /// Pinned (saved) group (`workspace-group-pin-v1`): kept as an empty
    /// saved group when its workspaces close.
    public var pinned: Bool
    /// The group this one sits in, for a nested sidebar-document group (remote-groups-DESIGN.md R1);
    /// nil at the top level and for every daemon (wire) group.
    public var parent: WorkspaceGroupID?
    /// Group levels above it: 0 at the top level.
    public var depth = 0

    public init(id: WorkspaceGroupID, name: String, color: String? = nil, collapsed: Bool = false, index: Int = 0,
                profile: ProfileID? = nil, topIndex: Int? = nil, icon: String? = nil, pinned: Bool = false,
                parent: WorkspaceGroupID? = nil, depth: Int = 0) {
        self.parent = parent
        self.depth = depth
        self.id = id
        self.name = name
        self.color = color
        self.collapsed = collapsed
        self.index = index
        self.profile = profile
        self.topIndex = topIndex
        self.icon = icon
        self.pinned = pinned
    }

    enum CodingKeys: String, CodingKey {
        case id, name, color, collapsed, index, profile, icon, pinned
        case topIndex = "top_index"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(WorkspaceGroupID.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        color = try c.decodeIfPresent(String.self, forKey: .color)
        collapsed = try c.decodeIfPresent(Bool.self, forKey: .collapsed) ?? false
        index = try c.decodeIfPresent(Int.self, forKey: .index) ?? 0
        profile = try c.decodeIfPresent(ProfileID.self, forKey: .profile)
        topIndex = try c.decodeIfPresent(Int.self, forKey: .topIndex)
        icon = try c.decodeIfPresent(String.self, forKey: .icon)
        pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
    }
}
