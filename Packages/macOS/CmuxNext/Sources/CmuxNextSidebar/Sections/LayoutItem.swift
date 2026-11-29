import Foundation

/// Destinations defined in code. Each is a launcher for a registry action
/// (the App maps them); the sidebar only knows the symbol and title.
public nonisolated enum SidebarBuiltIn: String, Hashable, Sendable, CaseIterable {
    case home
    case settings
    case account
    case notifications
    case history
    case bookmarks
    case appStore = "app_store"
    /// New-tab launchers, for sections.
    case newTerminal = "new_terminal"
    case newBrowser = "new_browser"
    case newAgentChat = "new_agent_chat"
    /// Customize Appearance (opens Settings > Appearance).
    case customize
    // Retired (S1, DOGFOOD-CALL-2026-10-06): "new_workspace" and
    // "import_sync" were sidebar items; their actions stay in the palette
    // and menus, and stored layouts drop them (`retiredItemOps`).
    /// Search Chats: the command palette's agent chats page.
    case searchChats = "search_chats"
    /// The Chief (Leo 2026-10-20): its conversation, its status and its subagents under it. Not in
    /// the default layout; Add to Sidebar adds it.
    case chief
    /// The Automations page (docs/automations-platonic-ideal.md section 8, option A): scheduled
    /// prompts and commands on this Mac and cmux Cloud. Not in the default layout; Add to Sidebar adds it.
    case automations
    /// The team's forum page (`experiments.forum`, off by default): threads from people and their agents. Not in
    /// the default layout; Add to Sidebar adds it, and it stays hidden while the experiment is off.
    case forum
<<<<<<< Updated upstream
    /// Every update in one list (`experiments.feed`, off by default): agent turns, approvals, PRs, CI and
    /// notifications, the Feed page as its own page (hq docs/design/feed-sidebar.md). Not in the default layout;
    /// Add to Sidebar adds it, and it stays hidden while the experiment is off.
    case feed
=======
>>>>>>> Stashed changes
}

/// What an item points at: a kind and a string value. Kinds this client
/// does not know are kept verbatim (L5).
public nonisolated struct LayoutItemRef: Hashable, Sendable, Codable {
    public var kind: String
    public var value: String

    public init(kind: String, value: String) {
        self.kind = kind
        self.value = value
    }

    public static let builtInKind = "built_in"
    public static let workspaceKind = "workspace"
    public static let tabKind = "tab"
    public static let roomKind = "room"
    public static let savedGroupKind = "saved_group"
    public static let urlKind = "url"
    /// An installed cmux app (`<publisher>/<name>`); its menu offers Hide.
    public static let appKind = "app"

    /// Whether a Pinned item of this ref belongs to one space: a link, tab or app (`SidebarDocBody.belongsToASpace`).
    public var belongsToASpace: Bool { [Self.urlKind, Self.tabKind, Self.appKind].contains(kind) }

    public static func builtIn(_ item: SidebarBuiltIn) -> LayoutItemRef { LayoutItemRef(kind: builtInKind, value: item.rawValue) }
    /// A qualified public workspace id (`<session>:ws_…`).
    public static func workspace(_ id: String) -> LayoutItemRef { LayoutItemRef(kind: workspaceKind, value: id) }
    /// A qualified public tab id (`<session>:tab_…`).
    public static func tab(_ id: String) -> LayoutItemRef { LayoutItemRef(kind: tabKind, value: id) }
    public static func room(_ id: String) -> LayoutItemRef { LayoutItemRef(kind: roomKind, value: id) }
    public static func savedGroup(_ id: String) -> LayoutItemRef { LayoutItemRef(kind: savedGroupKind, value: id) }
    public static func url(_ url: String) -> LayoutItemRef { LayoutItemRef(kind: urlKind, value: url) }
    public static func app(_ id: String) -> LayoutItemRef { LayoutItemRef(kind: appKind, value: id) }

    /// The built-in this ref names, or nil (another kind, or a built-in
    /// from a newer client).
    public var builtIn: SidebarBuiltIn? { kind == Self.builtInKind ? SidebarBuiltIn(rawValue: value) : nil }
}

public nonisolated struct LayoutItem: Hashable, Sendable, Codable, Identifiable {
    public var id: LayoutItemID
    public var ref: LayoutItemRef
    /// False: the item shows its icon only on a line (inline arrangement),
    /// like the account avatar beside Settings.
    public var showsLabel: Bool
    /// Columns this item takes on a grid section's line (1...12, of the
    /// arrangement's `columns`), like a CSS grid span; nil = one tile.
    /// Spans give items fractional widths: the default bottom row is
    /// Settings at 7 of 8 columns and the account at 1 (R53).
    public var span: Int?
    /// The title the item had when it was added (a workspace tile's
    /// workspace name), drawn while its reference does not resolve (a closed
    /// workspace). Stored with the item; nil for items that resolve by kind.
    public var label: String?
    /// The space whose windows draw this item (a Pinned link's, `SidebarDocProjection`); nil draws in every space.
    /// Not stored with the layout: the sidebar document keeps it on the item.
    public var room: String?

    /// Longest stored `label` (characters).
    public static let maxLabelLength = 200

    /// The app this item opens, for an app item.
    public var owningAppID: String? { ref.kind == LayoutItemRef.appKind ? ref.value : nil }

    public init(id: LayoutItemID, ref: LayoutItemRef, showsLabel: Bool = true, span: Int? = nil, label: String? = nil) {
        self.id = id
        self.ref = ref
        self.showsLabel = showsLabel
        self.span = span
        self.label = label.map { String($0.prefix(Self.maxLabelLength)) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    enum CodingKeys: String, CodingKey {
        case id, ref, span, label
        case showsLabel = "shows_label"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(LayoutItemID.self, forKey: .id)
        ref = try c.decode(LayoutItemRef.self, forKey: .ref)
        showsLabel = try c.decodeIfPresent(Bool.self, forKey: .showsLabel) ?? true
        span = try c.decodeIfPresent(Int.self, forKey: .span)
        label = try? c.decodeIfPresent(String.self, forKey: .label)
    }
}
