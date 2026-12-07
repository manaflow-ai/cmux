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
    /// The row's fields, in one shared storage: a copy of a row is one reference, and two copies of one row are
    /// known equal by that reference alone, so comparing or copying a list of 15,000 rows reads no field of a row
    /// that did not change. A write to a field of a row whose storage another copy holds copies the fields first.
    private var box: Box

    public var id: WorkspaceID { get { box.fields.id } _modify { unique(); yield &box.fields.id } }
    /// The machine whose daemon owns this workspace. Workspaces never move
    /// between machines; drops across machine sections are refused.
    public var machineID: MachineID { get { box.fields.machineID } _modify { unique(); yield &box.fields.machineID } }
    public var title: String { get { box.fields.title } _modify { unique(); yield &box.fields.title } }
    /// Row facts. Which ones a row shows is `sidebar.workspaceRow.*`
    /// (`WorkspaceRowContent`); none shows by default.
    /// The folder of the first tab that reports one, `~`-abbreviated.
    public var directory: String? { get { box.fields.directory } _modify { unique(); yield &box.fields.directory } }
    /// That tab's git branch.
    public var branch: String? { get { box.fields.branch } _modify { unique(); yield &box.fields.branch } }
    /// The front terminal's program, as the shell or program titles it.
    public var process: String? { get { box.fields.process } _modify { unique(); yield &box.fields.process } }
    /// The status line agents and hooks report (`cmux workspace status set`),
    /// without the entries other elements show (ports, pr).
    public var status: String? { get { box.fields.status } _modify { unique(); yield &box.fields.status } }
    /// Listening ports a hook reported (status entry `ports`).
    public var ports: String? { get { box.fields.ports } _modify { unique(); yield &box.fields.ports } }
    /// A pull request / CI badge a hook reported (status entry `pr`).
    public var pullRequest: String? { get { box.fields.pullRequest } _modify { unique(); yield &box.fields.pullRequest } }
    /// When an agent or a notification last changed the workspace.
    public var lastActivity: Date? { get { box.fields.lastActivity } _modify { unique(); yield &box.fields.lastActivity } }
    /// What the workspace's tabs are, for per-kind row settings.
    public var rowKind: WorkspaceRowKind { get { box.fields.rowKind } _modify { unique(); yield &box.fields.rowKind } }
    /// An agent turn runs in one of the workspace's tabs (daemon agent
    /// state): the row's working indicator.
    public var agentWorking: Bool { get { box.fields.agentWorking } _modify { unique(); yield &box.fields.agentWorking } }
    /// An agent chat here finished a turn nobody has seen yet (its lane is idle and unread, and the Priority view has
    /// not marked it read: `AgentPriorityRanking`'s done). The `experiments.agentBadges` Done pill; `agentChip` never
    /// says done (the row's blue dot does).
    public var agentDone: Bool { get { box.fields.agentDone } _modify { unique(); yield &box.fields.agentDone } }
    /// The Priority view's chip for the workspace's most urgent agent chat on this Mac
    /// (`sidebar.rowStatus`): needs you, done, failed or lost. Nil when every chat works or is idle.
    public var agentChip: SidebarPriorityEntry.State? { get { box.fields.agentChip } _modify { unique(); yield &box.fields.agentChip } }
    /// What the agent working in the workspace does right now (its acpmux lane's step, masked by
    /// acpmux; `sidebar.nowLine`): the row's "Now:" line. Nil while no chat on this Mac works.
    public var agentStep: String? { get { box.fields.agentStep } _modify { unique(); yield &box.fields.agentStep } }
    /// The user's icon or color, else the shown tab's page icon or favicon (``iconFromShownTab``). When nil, the row
    /// draws no icon (WORKSPACE-ROWS-NO-DEFAULT-ICON).
    public var icon: WorkspaceIcon? { get { box.fields.icon } _modify { unique(); yield &box.fields.icon } }
    /// ``icon`` is the shown tab's (its page's favicon, page icon or globe), not one the user chose: a pinned row
    /// draws its pin there, not the tab's mark (msg 40501, "shows gh logo instead of the pin logo").
    public var iconFromShownTab: Bool { get { box.fields.iconFromShownTab } _modify { unique(); yield &box.fields.iconFromShownTab } }
    /// The workspace's own color (workspace-metadata-v1 `color`), whatever icon it shows: the row's
    /// leading rail or fill under `workspaceColors.indicatorStyle` (#25653).
    public var color: GroupColor? { get { box.fields.color } _modify { unique(); yield &box.fields.color } }
    /// The kind of the workspace's selected tab.
    public var kind: SidebarWorkspaceKind { get { box.fields.kind } _modify { unique(); yield &box.fields.kind } }
    /// The brand id (CmuxAgentBrands) of the agent in the selected tab, whose
    /// mark is the row's type glyph; nil for other tabs and unknown agents.
    public var kindBrand: String? { get { box.fields.kindBrand } _modify { unique(); yield &box.fields.kindBrand } }
    public var unread: UnreadState { get { box.fields.unread } _modify { unique(); yield &box.fields.unread } }
    /// The row's status indicator: the merged status of the workspace's
    /// tabs and its own status entries (`StatusStack`), drawn by the
    /// shared `StatusIndicatorView`.
    public var activity: StatusIndicatorState { get { box.fields.activity } _modify { unique(); yield &box.fields.activity } }
    /// The winning report's style hint (`cmux status set --style`).
    public var activityStyle: StatusIndicatorStyle? { get { box.fields.activityStyle } _modify { unique(); yield &box.fields.activityStyle } }
    /// A look's particles glyph played in place of the loading indicator while the row works
    /// (`cmux.sidebar.rows/1` `indicator: {choreography, trigger}` or `"glyph"`); nil by default.
    public var activityGlyph: SidebarRowGlyph? { get { box.fields.activityGlyph } _modify { unique(); yield &box.fields.activityGlyph } }
    /// The winning report is an OSC 7501 program status record: the program opted in to the
    /// finer row icons (a shield for permission, each pending item), with
    /// `sidebar.detailedStatusIcons` off (Lawrence msg 1351).
    public var activityFromProgram: Bool { get { box.fields.activityFromProgram } _modify { unique(); yield &box.fields.activityFromProgram } }
    /// The brand id (CmuxAgentBrands) of an agent running in one of the workspace's
    /// tabs, a working or waiting one first; the row draws its mark per `SidebarAgentMarkVariant`.
    public var agentBrand: String? { get { box.fields.agentBrand } _modify { unique(); yield &box.fields.agentBrand } }
    /// A custom harness's own icon (user 12922), drawn instead of `agentBrand`'s mark when set.
    public var agentIcon: SidebarAgentIcon? { get { box.fields.agentIcon } _modify { unique(); yield &box.fields.agentIcon } }
    /// The Chief operating this chat, resolved from acpmux ownership tags.
    public var chiefAvatar: SidebarChiefAvatar? { get { box.fields.chiefAvatar } _modify { unique(); yield &box.fields.chiefAvatar } }
    /// That agent's name ("Claude Code", "Codex"): the hover card's agent line (cx-13w3).
    public var agentName: String? { get { box.fields.agentName } _modify { unique(); yield &box.fields.agentName } }
    /// The acpmux session of the row's agent chat (``AgentSessionRef/session`` of the tab the row names as its
    /// agent); nil for a row with no agent chat, or a new chat with no session yet. `appearance.agentSignature`
    /// draws its dot glyph from it (``SidebarAgentSignatures``).
    public var agentSessionID: String? { get { box.fields.agentSessionID } _modify { unique(); yield &box.fields.agentSessionID } }
    /// The name given to that agent's session (acpmux `displayName`, "Mango") and the one it had before
    /// (the newest of `formerNames`): the hover card's agent line says who it is ("Mango — fka claude-sr2").
    public var agentDisplayName: String? { get { box.fields.agentDisplayName } _modify { unique(); yield &box.fields.agentDisplayName } }
    public var agentFormerName: String? { get { box.fields.agentFormerName } _modify { unique(); yield &box.fields.agentFormerName } }
    /// The last message of the workspace's agent chat: an expanded row's second line (cx-13w3.1).
    public var lastMessage: String? { get { box.fields.lastMessage } _modify { unique(); yield &box.fields.lastMessage } }
    /// When the workspace's agent chat last changed what it does (acpmux `lane.since`: a turn started, ended,
    /// or began to wait). `lastActivity` counts only terminal agents' reports and notifications, so a chat
    /// workspace has none; this gives its row an age (``rowAge``). Nil for a workspace with no chat on this Mac.
    public var chatActivity: Date? { get { box.fields.chatActivity } _modify { unique(); yield &box.fields.chatActivity } }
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
    public var notificationText: String? { get { box.fields.notificationText } _modify { unique(); yield &box.fields.notificationText } }
    /// Determinate or indeterminate bar under the row: the workspace's
    /// reported progress, else a terminal's OSC 9;4 progress.
    public var progress: SidebarProgress? { get { box.fields.progress } _modify { unique(); yield &box.fields.progress } }
    /// Tabs in pane order, shown only when the sidebar tab setting is enabled.
    public var tabs: [SidebarTab] { get { box.fields.tabs } _modify { unique(); yield &box.fields.tabs } }
    /// The selected tab of the most recently focused pane (the tab the row stands for): the
    /// second crumb of a `SidebarRowTitleMode.breadcrumb` name. Nil for a workspace with no tabs.
    public var focusedTab: TabID? { get { box.fields.focusedTab } _modify { unique(); yield &box.fields.focusedTab } }
    /// Live daemon data, a saved row drawn before the daemon answered, or a
    /// placeholder (`SidebarRowState`).
    public var rowState: SidebarRowState { get { box.fields.rowState } _modify { unique(); yield &box.fields.rowState } }
    /// The user muted the workspace's notifications
    /// (`notifications.mutedWorkspaces`); the row draws a quiet mark.
    public var muted: Bool { get { box.fields.muted } _modify { unique(); yield &box.fields.muted } }
    /// False for a workspace no close path closes (the store's home
    /// workspace, `home_not_closable`): the row offers no close button.
    public var isClosable: Bool { get { box.fields.isClosable } _modify { unique(); yield &box.fields.isClosable } }
    /// The front tab's working directory, abbreviated (`~/src/app`): the
    /// bucket Group by Folder puts the row in. Nil when no tab reports one.
    public var folder: String? { get { box.fields.folder } _modify { unique(); yield &box.fields.folder } }
    /// A starting Cloud machine's stage (cx-lu8f), until the machine's own
    /// workspace replaces the row: an expanded row's meta line shows it (a
    /// compact row has no second line of its own, Leo 2026-10-30). Nil for
    /// every other row.
    public var stage: String? { get { box.fields.stage } _modify { unique(); yield &box.fields.stage } }
    /// Archived in the sidebar document (`extra.archived`, or under an archived group): the row
    /// draws dimmed at the end of its list (plans/cmux-next/archiving-DESIGN.md). Set by `arrange`.
    public var isArchived: Bool { get { box.fields.isArchived } _modify { unique(); yield &box.fields.isArchived } }
    /// Pinned inside its group in the sidebar document (`extra.pinned`, `SidebarDocProjection.pinnedInGroup`): the
    /// row draws a pin mark at rest, whatever its icon (https://github.com/manaflow-ai/cmux/issues/56146). Set by `arrange`.
    public var isPinnedInGroup: Bool { get { box.fields.isPinnedInGroup } _modify { unique(); yield &box.fields.isPinnedInGroup } }
    /// Agents acting in the workspace's tabs right now, in a stable order
    /// (`agent-presence-v1`); drawn only with `sidebar.presenceDots` on.
    public var presence: [SidebarPresence] { get { box.fields.presence } _modify { unique(); yield &box.fields.presence } }
    /// What agents and scripts reported (`cmux workspace status|log|progress`)
    /// beyond the ports and pr entries: the row's status block. Nil when
    /// nothing is reported.
    public var reported: SidebarWorkspaceStatus? { get { box.fields.reported } _modify { unique(); yield &box.fields.reported } }
    /// The sound of the workspace's tabs: a speaker on the row while a tab
    /// plays sound or is muted; a click on it mutes or unmutes them. Nil
    /// while every tab is silent.
    public var audio: SidebarWorkspaceAudio? { get { box.fields.audio } _modify { unique(); yield &box.fields.audio } }
    /// The workspace's checklist in list order (`workspace-checklist-v1`); empty without items.
    public var checklist: [SidebarChecklistItem] { get { box.fields.checklist } _modify { unique(); yield &box.fields.checklist } }
    /// The hover card's extra facts (elapsed time, model, task, command, needs-input reason).
    public var detail: SidebarWorkspaceDetail { get { box.fields.detail } _modify { unique(); yield &box.fields.detail } }
    /// Its agent chats' subagents, which the hover card counts and the row's failed mark reads; nil without any.
    public var subagents: SidebarSubagents? { get { box.fields.subagents } _modify { unique(); yield &box.fields.subagents } }
    /// The person's notes for the workspace (Edit Workspace Description…): the hover card shows it
    /// whole and an expanded row its first line (a compact row has no second line of its own). Nil while unset.
    public var workspaceDescription: String? { get { box.fields.workspaceDescription } _modify { unique(); yield &box.fields.workspaceDescription } }
    /// The task lane the person pinned (Mark as Done, Set Workspace Status): the hover card names
    /// it and done-fold logic can use it. Nil while automatic.
    public var taskStatus: SidebarTaskStatus? { get { box.fields.taskStatus } _modify { unique(); yield &box.fields.taskStatus } }
    /// The title's weight from the user's row decoration (`SidebarRowDecoration`); nil is the
    /// default (regular).
    public var titleWeight: SidebarRowDecoration.Weight? { get { box.fields.titleWeight } _modify { unique(); yield &box.fields.titleWeight } }
    /// The split layout of its shown screen, for the hover card's miniature; nil for one pane or an unmapped row.
    public var paneShape: SidebarPaneShape? { get { box.fields.paneShape } _modify { unique(); yield &box.fields.paneShape } }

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
        box = Box(Fields(
            id: id,
            machineID: machineID,
            title: title,
            directory: directory,
            branch: branch,
            process: process,
            status: status,
            ports: ports,
            pullRequest: pullRequest,
            lastActivity: lastActivity,
            rowKind: rowKind,
            agentWorking: agentWorking,
            icon: icon,
            color: color,
            kind: kind,
            kindBrand: kindBrand,
            unread: unread,
            activity: activity,
            activityStyle: activityStyle,
            agentBrand: agentBrand,
            agentIcon: agentIcon,
            agentName: agentName,
            progress: progress,
            tabs: tabs,
            rowState: rowState,
            muted: muted,
            isClosable: isClosable,
            folder: folder,
            stage: stage
        ))
    }

    /// Whether the two are one row's storage: copies of one value nothing wrote to since. Equal rows made apart are not.
    func isSameCopy(as other: SidebarWorkspace) -> Bool { box === other.box }

    public static func == (lhs: SidebarWorkspace, rhs: SidebarWorkspace) -> Bool {
        lhs.box === rhs.box || lhs.box.fields == rhs.box.fields
    }

    public func hash(into hasher: inout Hasher) { hasher.combine(box.fields) }

    /// Gives this row its own storage before a write when another copy shares it.
    private mutating func unique() {
        if !isKnownUniquelyReferenced(&box) { box = Box(box.fields) }
    }

    /// The stored fields (the documentation of each is on the row's property of the same name).
    private struct Fields: Hashable, Sendable {
        var id: WorkspaceID
        var machineID: MachineID
        var title: String
        var directory: String?
        var branch: String?
        var process: String?
        var status: String?
        var ports: String?
        var pullRequest: String?
        var lastActivity: Date?
        var rowKind: WorkspaceRowKind
        var agentWorking: Bool
        var agentDone: Bool = false
        var agentChip: SidebarPriorityEntry.State?
        var agentStep: String?
        var icon: WorkspaceIcon?
        var iconFromShownTab: Bool = false
        var color: GroupColor?
        var kind: SidebarWorkspaceKind
        var kindBrand: String?
        var unread: UnreadState
        var activity: StatusIndicatorState
        var activityStyle: StatusIndicatorStyle?
        var activityGlyph: SidebarRowGlyph?
        var activityFromProgram: Bool = false
        var agentBrand: String?
        var agentIcon: SidebarAgentIcon?
        var chiefAvatar: SidebarChiefAvatar?
        var agentName: String?
        var agentSessionID: String?
        var agentDisplayName: String?
        var agentFormerName: String?
        var lastMessage: String?
        var chatActivity: Date?
        var notificationText: String?
        var progress: SidebarProgress?
        var tabs: [SidebarTab]
        var focusedTab: TabID?
        var rowState: SidebarRowState
        var muted: Bool
        var isClosable: Bool
        var folder: String?
        var stage: String?
        var isArchived: Bool = false
        var isPinnedInGroup: Bool = false
        var presence: [SidebarPresence] = []
        var reported: SidebarWorkspaceStatus?
        var audio: SidebarWorkspaceAudio?
        var checklist: [SidebarChecklistItem] = []
        var detail: SidebarWorkspaceDetail = SidebarWorkspaceDetail()
        var subagents: SidebarSubagents?
        var workspaceDescription: String?
        var taskStatus: SidebarTaskStatus?
        var titleWeight: SidebarRowDecoration.Weight?
        var paneShape: SidebarPaneShape?

        init(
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

    /// The shared storage of one row's fields.
    // concurrency-allow: `fields` is written only by `unique()`'s holder, after `isKnownUniquelyReferenced` shows no
    // other copy holds this box (copy-on-write, as Array's buffer); a box two copies share is never written.
    private final class Box: @unchecked Sendable {
        var fields: Fields
        init(_ fields: Fields) { self.fields = fields }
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
