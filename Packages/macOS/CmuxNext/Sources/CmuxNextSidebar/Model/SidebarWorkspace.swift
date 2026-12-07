public import CmuxNextDesign
public import CmuxNextIcons
public import Foundation

/// Unread state for the badge.
public nonisolated enum UnreadState: Hashable, Sendable {
    case none
    case dot
    case count(Int)

    public var isUnread: Bool {
        switch self {
        case .none: false
        case .dot: true
        case let .count(n): n > 0
        }
    }
}

/// What a workspace row shows: the kind of its selected tab.
public nonisolated enum SidebarWorkspaceKind: String, Codable, Hashable, Sendable {
    /// An agent: an agent chat, a Home conversation or an agent terminal.
    case harness
    /// A terminal or remote terminal.
    case terminal
    /// A browser page.
    case browser

    /// The leading symbol shown when the workspace has no custom icon.
    public var symbol: String {
        switch self {
        case .harness: "bubble.left.and.text.bubble.right"
        case .terminal: "terminal"
        case .browser: "globe"
        }
    }

    /// The matching built-in icon-pack glyph for rows without a custom icon.
    public var iconName: IconName {
        switch self {
        case .harness: .agentChat
        case .terminal: .terminal
        // The browser tab's own globe (Lucas 2026-11-14: one icon on the tab and its sidebar row).
        case .browser: .tabBrowser
        }
    }
}

/// One workspace row.
public nonisolated struct SidebarWorkspace: Identifiable, Hashable, Sendable {
    /// Monotonic version stamped by `SidebarRowFeed` (and `decorated`) when a row's visible fields change.
    /// Ignored by `SidebarWorkspace` equality/hashing so `RowContentCache` can key lookups
    /// by `(WorkspaceID, version)` in O(1) without hashing 50+ fields. Any direct mutation of a
    /// `SidebarWorkspace` field clears `value` to `0` so external edits never hit stale cached content.
    public nonisolated struct ContentVersion: Hashable, Sendable {
        public var value: UInt64
        public init(_ value: UInt64 = 0) { self.value = value }
        public static func == (_: Self, _: Self) -> Bool { true }
        public func hash(into _: inout Hasher) {}
    }
    public var id: WorkspaceID { didSet { contentVersion.value = 0 } }
    public var contentVersion = ContentVersion()
    /// The machine whose daemon owns this workspace. Workspaces never move
    /// between machines; drops across machine sections are refused.
    public var machineID: MachineID { didSet { contentVersion.value = 0 } }
    public var title: String { didSet { contentVersion.value = 0 } }
    /// Row facts. Which ones a row shows is `sidebar.workspaceRow.*`
    /// (`WorkspaceRowContent`); none shows by default.
    /// The folder of the first tab that reports one, `~`-abbreviated.
    public var directory: String? { didSet { contentVersion.value = 0 } }
    /// That tab's git branch.
    public var branch: String? { didSet { contentVersion.value = 0 } }
    /// The front terminal's program, as the shell or program titles it.
    public var process: String? { didSet { contentVersion.value = 0 } }
    /// The status line agents and hooks report (`cmux workspace status set`),
    /// without the entries other elements show (ports, pr).
    public var status: String? { didSet { contentVersion.value = 0 } }
    /// Listening ports a hook reported (status entry `ports`).
    public var ports: String? { didSet { contentVersion.value = 0 } }
    /// A pull request / CI badge a hook reported (status entry `pr`).
    public var pullRequest: String? { didSet { contentVersion.value = 0 } }
    /// When an agent or a notification last changed the workspace.
    public var lastActivity: Date? { didSet { contentVersion.value = 0 } }
    /// What the workspace's tabs are, for per-kind row settings.
    public var rowKind: WorkspaceRowKind { didSet { contentVersion.value = 0 } }
    /// An agent turn runs in one of the workspace's tabs (daemon agent
    /// state): the row's working indicator.
    public var agentWorking: Bool { didSet { contentVersion.value = 0 } }
    /// An agent chat here finished a turn nobody has seen yet (its lane is idle and unread, and the Priority view has
    /// not marked it read: `AgentPriorityRanking`'s done). The `experiments.agentBadges` Done pill; `agentChip` never
    /// says done (the row's blue dot does).
    public var agentDone = false { didSet { contentVersion.value = 0 } }
    /// The Priority view's chip for the workspace's most urgent agent chat on this Mac
    /// (`sidebar.rowStatus`): needs you, done, failed or lost. Nil when every chat works or is idle.
    public var agentChip: SidebarPriorityEntry.State? { didSet { contentVersion.value = 0 } }
    /// What the agent working in the workspace does right now (its acpmux lane's step, masked by
    /// acpmux; `sidebar.nowLine`): the row's "Now:" line. Nil while no chat on this Mac works.
    public var agentStep: String? { didSet { contentVersion.value = 0 } }
    /// The user's icon or color, else the shown tab's page icon or favicon (``iconFromShownTab``). When nil, the row
    /// draws no icon (WORKSPACE-ROWS-NO-DEFAULT-ICON).
    public var icon: WorkspaceIcon? { didSet { contentVersion.value = 0 } }
    /// ``icon`` is the shown tab's (its page's favicon, page icon or globe), not one the user chose: a pinned row
    /// draws its pin there, not the tab's mark (msg 40501, "shows gh logo instead of the pin logo").
    public var iconFromShownTab = false { didSet { contentVersion.value = 0 } }
    /// The workspace's own color (workspace-metadata-v1 `color`), whatever icon it shows: the row's
    /// leading rail or fill under `workspaceColors.indicatorStyle` (#25653).
    public var color: GroupColor? { didSet { contentVersion.value = 0 } }
    /// The kind of the workspace's selected tab.
    public var kind: SidebarWorkspaceKind { didSet { contentVersion.value = 0 } }
    /// The brand id (CmuxAgentBrands) of the agent in the selected tab, whose
    /// mark is the row's type glyph; nil for other tabs and unknown agents.
    public var kindBrand: String? { didSet { contentVersion.value = 0 } }
    public var unread: UnreadState { didSet { contentVersion.value = 0 } }
    /// The row's status indicator: the merged status of the workspace's
    /// tabs and its own status entries (`StatusStack`), drawn by the
    /// shared `StatusIndicatorView`.
    public var activity: StatusIndicatorState { didSet { contentVersion.value = 0 } }
    /// The winning report's style hint (`cmux status set --style`).
    public var activityStyle: StatusIndicatorStyle? { didSet { contentVersion.value = 0 } }
    /// A look's particles glyph played in place of the loading indicator while the row works
    /// (`cmux.sidebar.rows/1` `indicator: {choreography, trigger}` or `"glyph"`); nil by default.
    public var activityGlyph: SidebarRowGlyph? { didSet { contentVersion.value = 0 } }
    /// The winning report is an OSC 7501 program status record: the program opted in to the
    /// finer row icons (a shield for permission, each pending item), with
    /// `sidebar.detailedStatusIcons` off (Lawrence msg 1351).
    public var activityFromProgram = false { didSet { contentVersion.value = 0 } }
    /// The brand id (CmuxAgentBrands) of an agent running in one of the workspace's
    /// tabs, a working or waiting one first; the row draws its mark per `SidebarAgentMarkVariant`.
    public var agentBrand: String? { didSet { contentVersion.value = 0 } }
    /// A custom harness's own icon (user 12922), drawn instead of `agentBrand`'s mark when set.
    public var agentIcon: SidebarAgentIcon? { didSet { contentVersion.value = 0 } }
    /// The Chief operating this chat, resolved from acpmux ownership tags.
    public var chiefAvatar: SidebarChiefAvatar? { didSet { contentVersion.value = 0 } }
    /// That agent's name ("Claude Code", "Codex"): the hover card's agent line (cx-13w3).
    public var agentName: String? { didSet { contentVersion.value = 0 } }
    /// The acpmux session of the row's agent chat (``AgentSessionRef/session`` of the tab the row names as its
    /// agent); nil for a row with no agent chat, or a new chat with no session yet. `appearance.agentSignature`
    /// draws its dot glyph from it (``SidebarAgentSignatures``).
    public var agentSessionID: String? { didSet { contentVersion.value = 0 } }
    /// The name given to that agent's session (acpmux `displayName`, "Mango") and the one it had before
    /// (the newest of `formerNames`): the hover card's agent line says who it is ("Mango — fka claude-sr2").
    public var agentDisplayName: String? { didSet { contentVersion.value = 0 } }
    public var agentFormerName: String? { didSet { contentVersion.value = 0 } }
    /// The last message of the workspace's agent chat: an expanded row's second line (cx-13w3.1).
    public var lastMessage: String? { didSet { contentVersion.value = 0 } }
    /// When the workspace's agent chat last changed what it does (acpmux `lane.since`: a turn started, ended,
    /// or began to wait). `lastActivity` counts only terminal agents' reports and notifications, so a chat
    /// workspace has none; this gives its row an age (``rowAge``). Nil for a workspace with no chat on this Mac.
    public var chatActivity: Date? { didSet { contentVersion.value = 0 } }
    /// The time a row's age reads (`sidebar.showTimestamps`, the Last Activity element): the newer of
    /// ``lastActivity`` and ``chatActivity``. Sorting, grouping and hover cards keep reading ``lastActivity``.
    public var rowAge: Date? {
        switch (lastActivity, chatActivity) {
        case let (a?, b?): max(a, b)
        case let (a, b): a ?? b
        }
    }
    /// The text of the newest unread notification in the workspace's tabs
    /// (`WorkspaceRowElement.notification`); nil once they are read.
    public var notificationText: String? { didSet { contentVersion.value = 0 } }
    /// Determinate or indeterminate bar under the row: the workspace's
    /// reported progress, else a terminal's OSC 9;4 progress.
    public var progress: SidebarProgress? { didSet { contentVersion.value = 0 } }
    /// Tabs in pane order, shown only when the sidebar tab setting is enabled.
    public var tabs: [SidebarTab] { didSet { contentVersion.value = 0 } }
    /// The selected tab of the most recently focused pane (the tab the row stands for): the
    /// second crumb of a `SidebarRowTitleMode.breadcrumb` name. Nil for a workspace with no tabs.
    public var focusedTab: TabID? { didSet { contentVersion.value = 0 } }
    /// Live daemon data, a saved row drawn before the daemon answered, or a
    /// placeholder (`SidebarRowState`).
    public var rowState: SidebarRowState { didSet { contentVersion.value = 0 } }
    /// The user muted the workspace's notifications
    /// (`notifications.mutedWorkspaces`); the row draws a quiet mark.
    public var muted: Bool { didSet { contentVersion.value = 0 } }
    /// False for a workspace no close path closes (the store's home
    /// workspace, `home_not_closable`): the row offers no close button.
    public var isClosable: Bool { didSet { contentVersion.value = 0 } }
    /// The front tab's working directory, abbreviated (`~/src/app`): the
    /// bucket Group by Folder puts the row in. Nil when no tab reports one.
    public var folder: String? { didSet { contentVersion.value = 0 } }
    /// A starting Cloud machine's stage (cx-lu8f), until the machine's own
    /// workspace replaces the row: an expanded row's meta line shows it (a
    /// compact row has no second line of its own, Leo 2026-10-30). Nil for
    /// every other row.
    public var stage: String? { didSet { contentVersion.value = 0 } }
    /// Archived in the sidebar document (`extra.archived`, or under an archived group): the row
    /// draws dimmed at the end of its list (plans/cmux-next/archiving-DESIGN.md). Set by `arrange`.
    public var isArchived = false { didSet { contentVersion.value = 0 } }
    /// Pinned inside its group in the sidebar document (`extra.pinned`, `SidebarDocProjection.pinnedInGroup`): the
    /// row draws a pin mark at rest, whatever its icon (https://github.com/manaflow-ai/cmux/issues/56146). Set by `arrange`.
    public var isPinnedInGroup = false { didSet { contentVersion.value = 0 } }
    /// Agents acting in the workspace's tabs right now, in a stable order
    /// (`agent-presence-v1`); drawn only with `sidebar.presenceDots` on.
    public var presence: [SidebarPresence] = [] { didSet { contentVersion.value = 0 } }
    /// What agents and scripts reported (`cmux workspace status|log|progress`)
    /// beyond the ports and pr entries: the row's status block. Nil when
    /// nothing is reported.
    public var reported: SidebarWorkspaceStatus? { didSet { contentVersion.value = 0 } }
    /// The sound of the workspace's tabs: a speaker on the row while a tab
    /// plays sound or is muted; a click on it mutes or unmutes them. Nil
    /// while every tab is silent.
    public var audio: SidebarWorkspaceAudio? { didSet { contentVersion.value = 0 } }
    /// The workspace's checklist in list order (`workspace-checklist-v1`); empty without items.
    public var checklist: [SidebarChecklistItem] = [] { didSet { contentVersion.value = 0 } }
    /// The hover card's extra facts (elapsed time, model, task, command, needs-input reason).
    public var detail = SidebarWorkspaceDetail() { didSet { contentVersion.value = 0 } }
    /// Its agent chats' subagents, which the hover card counts and the row's failed mark reads; nil without any.
    public var subagents: SidebarSubagents? { didSet { contentVersion.value = 0 } }
    /// The person's notes for the workspace (Edit Workspace Description…): the hover card shows it
    /// whole and an expanded row its first line (a compact row has no second line of its own). Nil while unset.
    public var workspaceDescription: String? { didSet { contentVersion.value = 0 } }
    /// The task lane the person pinned (Mark as Done, Set Workspace Status): the hover card names
    /// it and done-fold logic can use it. Nil while automatic.
    public var taskStatus: SidebarTaskStatus? { didSet { contentVersion.value = 0 } }
    /// The title's weight from the user's row decoration (`SidebarRowDecoration`); nil is the
    /// default (regular).
    public var titleWeight: SidebarRowDecoration.Weight? { didSet { contentVersion.value = 0 } }
    /// The split layout of its shown screen, for the hover card's miniature; nil for one pane or an unmapped row.
    public var paneShape: SidebarPaneShape? { didSet { contentVersion.value = 0 } }

    public init(
        id: WorkspaceID,
        machineID: MachineID = .local,
        title: String,
        directory: String? = nil,
        branch: String? = nil,
        process: String? = nil,
        status: String? = nil,
        ports: String? = nil,
        pullRequest: String? = nil,
        lastActivity: Date? = nil,
        rowKind: WorkspaceRowKind? = nil,
        agentWorking: Bool = false,
        icon: WorkspaceIcon? = nil,
        color: GroupColor? = nil,
        kind: SidebarWorkspaceKind = .terminal,
        kindBrand: String? = nil,
        unread: UnreadState = .none,
        activity: StatusIndicatorState = .idle,
        activityStyle: StatusIndicatorStyle? = nil,
        agentBrand: String? = nil,
        agentIcon: SidebarAgentIcon? = nil,
        agentName: String? = nil,
        progress: SidebarProgress? = nil,
        tabs: [SidebarTab] = [],
        rowState: SidebarRowState = .live,
        muted: Bool = false,
        isClosable: Bool = true,
        folder: String? = nil,
        stage: String? = nil
    ) {
        self.id = id
        self.machineID = machineID
        self.title = title
        self.directory = directory
        self.branch = branch
        self.process = process
        self.status = status
        self.ports = ports
        self.pullRequest = pullRequest
        self.lastActivity = lastActivity
        self.rowKind = rowKind ?? kind.rowKind
        self.agentWorking = agentWorking
        self.icon = icon
        self.color = color
        self.kind = kind
        self.kindBrand = kindBrand
        self.unread = unread
        self.activity = activity
        self.activityStyle = activityStyle
        self.agentBrand = agentBrand
        self.agentIcon = agentIcon
        self.agentName = agentName
        self.progress = progress
        self.tabs = tabs
        self.rowState = rowState
        self.muted = muted
        self.isClosable = isClosable
        self.folder = folder
        self.stage = stage
    }
}

nonisolated extension SidebarWorkspaceKind {
    /// The row kind of a workspace whose tabs are all of this kind.
    public var rowKind: WorkspaceRowKind {
        switch self {
        case .harness: .agent
        case .terminal: .terminal
        case .browser: .browser
        }
    }
}

nonisolated extension SidebarWorkspace {
    /// The folder and branch, for the hover card and the filter (not a row
    /// element: the row shows each through its own setting).
    public var folderLine: String? {
        let parts = [directory, branch].compactMap { $0?.isEmpty == false ? $0 : nil }
        return parts.isEmpty ? nil : parts.joined(separator: WorkspaceRowContent.separator)
    }
}
