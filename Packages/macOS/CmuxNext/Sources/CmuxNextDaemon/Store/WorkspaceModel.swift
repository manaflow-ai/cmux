import Foundation
public import Observation

@Observable @MainActor
public final class WorkspaceModel: Identifiable {
    /// Durable key (or `handle:<n>` on servers without the registry).
    public let id: String
    public internal(set) var key: WorkspaceKey?
    public internal(set) var handle: WorkspaceHandle
    /// Durable resource id (`ws_…`) on registry daemons.
    public internal(set) var resourceID: ResourceID?
    public internal(set) var name: String { didSet { if name != oldValue { rowChanged() } } }
    public internal(set) var nameSource: WorkspaceNameSource { didSet { if nameSource != oldValue { rowChanged() } } }
    public internal(set) var nameRevision: UInt64 { didSet { if nameRevision != oldValue { rowChanged() } } }
    /// The screens in order. While the store holds them (a pending create's overlay takes its stand-in screen out
    /// and puts it back around each daemon batch), writes are held and the lift publishes only the net change, once.
    public internal(set) var screens: [ScreenModel] {
        get {
            access(keyPath: \.screens)
            return screenList
        }
        set {
            guard screensBeforeHold == nil else {
                screenList = newValue
                return
            }
            let same = screenList.elementsEqual(newValue, by: ===)
            withMutation(keyPath: \.screens) { screenList = newValue }
            adoptUnread()
            if !same { rowChanged() }
        }
    }
    @ObservationIgnored private var screenList: [ScreenModel] = []
    @ObservationIgnored private var screensBeforeHold: [ScreenModel]?
    /// The pane `handle` of one of its screens: what a view mapped from this model mounts, also while no store indexes
    /// the model (the next Cmd-N's workspace, reserved before its key: `DaemonStore.reserveWorkspace`).
    public func pane(_ handle: PaneID) -> PaneModel? { screens.lazy.compactMap { $0.pane(handle) }.first }
    /// Screen group runs in screen order (`screen-groups-v1`).
    public internal(set) var screenGroups: [ScreenGroupSnapshot]
    public internal(set) var group: WorkspaceGroupID?
    public internal(set) var color: String? { didSet { if color != oldValue { rowChanged() } } }
    public internal(set) var icon: String? { didSet { if icon != oldValue { rowChanged() } } }
    public internal(set) var title: String? { didSet { if title != oldValue { rowChanged() } } }
    /// Closed by the daemon at its next start (incognito); from the daemon's
    /// state resources (`DaemonStore.session`).
    public internal(set) var ephemeral = false { didSet { if ephemeral != oldValue { rowChanged() } } }
    /// The folder new agent chats of this workspace start in, set by the user with "Choose
    /// Folder…" (`workspace.agent_folder.set`); from the daemon's state resources.
    public internal(set) var agentFolder: String?
    /// The person's notes for the workspace (Edit Workspace Description…,
    /// `workspace-description-v1`); from the daemon's state resources.
    public internal(set) var workspaceDescription: String? { didSet { if workspaceDescription != oldValue { rowChanged() } } }
    /// The task lane the person pinned (Mark as Done, Set Workspace Status,
    /// `workspace-status-v1`); nil is automatic. From the daemon's state resources.
    public internal(set) var taskStatus: WorkspaceTaskStatus? { didSet { if taskStatus != oldValue { rowChanged() } } }
    /// Who made the workspace and why (`extra.created_by`): the person, an agent session or a
    /// script; nil on a daemon that does not say. From the daemon's state resources.
    public internal(set) var createdBy: WorkspaceCreator? { didSet { if createdBy != oldValue { rowChanged() } } }
    /// Status line, progress, and newest log line hooks and the CLI report
    /// (`workspace_status.*`); from the daemon's state resources.
    public internal(set) var status: WorkspaceStatus? { didSet { if status != oldValue { rowChanged() } } }
    /// The checklist, in list order (`workspace_checklist.*`, `workspace-checklist-v1`); from the
    /// daemon's state resources. Empty without items or on a daemon that keeps none.
    public internal(set) var checklist: [WorkspaceChecklistItem] = [] { didSet { if checklist != oldValue { rowChanged() } } }
    /// Screen groups come from the daemon's state resources.
    @ObservationIgnored var screenGroupsFromState = false
    /// Cmd-N's stand-in pane this workspace took over, and the daemon's surface of its first tab (the New Tab page),
    /// set when Cmd-N's create left the intent log: a create pressed on that stand-in and sent after the hand-over
    /// still lands in the pane the person pressed it in (``DaemonStore/daemonTarget(_:)``). Lives as long as the
    /// workspace, so it needs no cap.
    @ObservationIgnored var tookOverStandIn: (pane: PaneID, firstTab: SurfaceID?)?
    /// Listed in the sidebar's Pinned section (`workspace-pin-v1`).
    public internal(set) var pinned: Bool
    /// The daemon's copy of Keep Workspace Awake (`workspace-keep-awake-v1`), which its freeing timer honors;
    /// the app's own set is `WorkspaceKeepAwakeStore`, mirrored here by `WorkspaceKeepAwakeFlags`.
    public internal(set) var keepAwake = false
    /// Marked unread by hand (`notification-mark-unread-v1`), apart from
    /// notification markers; cleared when the workspace is used.
    public internal(set) var markedUnread: Bool { didSet { noteUnreadChange(); if markedUnread != oldValue { rowChanged() } } }
    /// `home` for the store's home workspace (`workspace-kind-v1`).
    public internal(set) var kind: String? { didSet { if kind != oldValue { rowChanged() } } }
    /// The app of an app workspace (`app-screens-v1`): its one pane shows the
    /// app without a tab strip.
    public internal(set) var app: String?
    /// The daemon's recovery workspace (`workspace-recovered-v1`); nil on older daemons.
    public internal(set) var recovered: Bool?
    /// Daemon rollup (`notification-ack-v1`); nil on older daemons.
    public internal(set) var daemonUnreadCount: Int? { didSet { noteUnreadChange(); if daemonUnreadCount != oldValue { rowChanged() } } }

    /// A stand-in Cmd-N shows before the daemon has the workspace (``ProvisionalWorkspace``):
    /// its handle names no daemon workspace, so no command may target it yet.
    public var isProvisional: Bool { ProvisionalWorkspace.isProvisional(handle) }
    /// Its id in the store's list check: a stand-in's takeover by the daemon's workspace is a list change.
    var listID: String { isProvisional ? id + "~" : id }

    /// Custom title when set, else the name.
    public var displayName: String {
        if let title, !title.isEmpty { return title }
        return name
    }

    /// Nobody named the workspace: no title, and the daemon's default name.
    public var isUnnamed: Bool {
        guard (title ?? "").isEmpty, Self.isDefaultName(name) else { return false }
        let legacyMarker = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name == "~"
        return !legacyMarker || nameSource == .auto
    }

    /// True for a name the daemon gave (`workspace-N`, its default), including
    /// the empty and home-folder defaults retained by older daemons.
    /// A user could name a workspace `workspace-7` by hand; the daemon
    /// records no "named by the user" flag, so that name reads as default.
    public nonisolated static func isDefaultName(_ name: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty || name == "~" || isNumberedDefaultName(name)
    }

    /// True for the daemon's numbered default, `workspace-N`. Never renamed (name revision 0), it is
    /// no one's choice whatever source the daemon recorded: Cmd-N sends the `workspace-N` it already
    /// shows with its create, and daemons recorded that requested name as the user's (#26680).
    /// Exact, untrimmed, like the daemon's `is_default_workspace_name`: a `workspace-N` padded with
    /// spaces is a person's text, and the daemon refuses an automatic rename over it.
    public nonisolated static func isNumberedDefaultName(_ name: String) -> Bool {
        guard name.hasPrefix("workspace-") else { return false }
        let number = name.dropFirst("workspace-".count)
        return !number.isEmpty && number.allSatisfy(\.isASCII) && number.allSatisfy(\.isNumber)
    }

    /// Whether the sidebar row draws an unread mark (cmux-layout-reducer `sidebar_face.rs` `unread`): an unread
    /// tab, marked unread by hand, or a tab marked unread or asking for the person. The workspace row menu and
    /// Toggle Unread (Option-Command-U) offer Mark as Read by it, else Mark as Unread (#44931).
    public var showsUnreadDot: Bool {
        unreadCount > 0 || markedUnread || screens.contains { $0.panes.contains { $0.tabs.contains { $0.markedUnread || $0.attention != nil } } }
    }

    /// Tabs with an unread marker, counted from the mirrored tabs, which
    /// every tab delta (an acknowledgement included) keeps current. The
    /// daemon rollup arrives only with workspace snapshots, so it goes stale
    /// after an ack; it serves only a workspace whose tree is not mirrored.
    /// Kept per workspace as its tabs change (``mirroredUnreadTabs``): reading it observes this
    /// workspace's count, never its tabs.
    public var unreadCount: Int {
        guard !screens.isEmpty else { return daemonUnreadCount ?? 0 }
        return mirroredUnreadTabs
    }

    /// Unread tabs in the mirrored screens, assigned only when the count changes.
    public private(set) var mirroredUnreadTabs = 0 { didSet { if mirroredUnreadTabs != oldValue { rowChanged() } } }
    /// Its screens' unread count (``UnreadTally``), kept by ``recountUnread()``.
    @ObservationIgnored private(set) var unread = UnreadTally()
    /// The store that sums this workspace.
    @ObservationIgnored weak var unreadStore: DaemonStore?

    /// What this workspace adds to ``DaemonStore/unreadTotals``: its unread tabs (the daemon's
    /// rollup while its tree is not mirrored), or 1 when it has none and is marked unread by hand.
    var unreadContribution: UnreadTotals {
        let tabs = screens.isEmpty ? daemonUnreadCount ?? 0 : unread.tabs
        return UnreadTotals(tabs: tabs == 0 && markedUnread ? 1 : tabs, conversations: screens.isEmpty ? [:] : unread.conversations,
                            markedWorkspaces: markedUnread ? 1 : 0)
    }

    /// The screens changed: they report to this workspace, which recounts.
    private func adoptUnread() {
        for screen in screens where screen.unreadWorkspace !== self { screen.unreadWorkspace = self }
        recountUnread()
    }

    /// Counts its screens again and tells the store.
    func recountUnread() {
        var tally = UnreadTally()
        for screen in screens { tally.add(screen.unread) }
        if tally != unread {
            unread = tally
            if mirroredUnreadTabs != tally.tabs { mirroredUnreadTabs = tally.tabs }
        }
        noteUnreadChange()
    }

    /// The contribution the store last summed (``DaemonStore/adoptUnread(from:)`` sets it when the workspace joins).
    @ObservationIgnored var summedContribution = UnreadTotals()

    /// Tells the store when what this workspace adds changed: the store adds the difference, O(1).
    private func noteUnreadChange() {
        let contribution = unreadContribution
        guard contribution != summedContribution else { return }
        let old = summedContribution
        summedContribution = contribution
        unreadStore?.unreadContributionChanged(from: old, to: contribution)
    }

    init(_ s: WorkspaceSnapshot) {
        id = Self.identity(s)
        key = s.key
        handle = s.id
        resourceID = s.resourceID
        name = s.name
        nameSource = s.nameSource
        nameRevision = s.nameRevision
        screenList = s.screens.map(ScreenModel.init)
        screenGroups = s.screenGroups
        group = s.group
        color = s.color
        icon = s.icon
        title = s.title
        pinned = s.pinned
        keepAwake = s.keepAwake
        markedUnread = s.markedUnread
        kind = s.kind
        app = s.app
        recovered = s.recovered
        daemonUnreadCount = s.unreadCount
        adoptUnread()
    }

    nonisolated static func identity(_ s: WorkspaceSnapshot) -> String {
        s.key?.rawValue ?? "handle:\(s.id.rawValue)"
    }

    func update(_ s: WorkspaceSnapshot) {
        if key != s.key { key = s.key }
        if resourceID != s.resourceID { resourceID = s.resourceID }
        if handle != s.id { handle = s.id }
        if name != s.name { name = s.name }
        if nameSource != s.nameSource { nameSource = s.nameSource }
        if nameRevision != s.nameRevision { nameRevision = s.nameRevision }
        if group != s.group { group = s.group }
        if color != s.color { color = s.color }
        if icon != s.icon { icon = s.icon }
        if title != s.title { title = s.title }
        if pinned != s.pinned { pinned = s.pinned }
        if keepAwake != s.keepAwake { keepAwake = s.keepAwake }
        if markedUnread != s.markedUnread { markedUnread = s.markedUnread }
        if kind != s.kind { kind = s.kind }
        if app != s.app { app = s.app }
        if recovered != s.recovered { recovered = s.recovered }
        if daemonUnreadCount != s.unreadCount { daemonUnreadCount = s.unreadCount }
        if !screenGroupsFromState, screenGroups != s.screenGroups { screenGroups = s.screenGroups }
        if let reordered = reconcile(screens, with: s.screens, id: ScreenModel.identity, make: ScreenModel.init, update: { $0.update($1) }) {
            screens = reordered
        }
    }

    /// Lays the daemon's workspace state over the record.
    func applyState(ephemeral: Bool, agentFolder: String? = nil, notes: SessionStateMirror.WorkspaceNotes = .init(),
                    status: WorkspaceStatus?, checklist: [WorkspaceChecklistItem] = [],
                    screenGroups groups: [ScreenGroupSnapshot]?) {
        if self.ephemeral != ephemeral { self.ephemeral = ephemeral }
        if self.agentFolder != agentFolder { self.agentFolder = agentFolder }
        if workspaceDescription != notes.description { workspaceDescription = notes.description }
        if taskStatus != notes.taskStatus { taskStatus = notes.taskStatus }
        if createdBy != notes.createdBy { createdBy = notes.createdBy }
        if self.status != status { self.status = status }
        if self.checklist != checklist { self.checklist = checklist }
        screenGroupsFromState = groups != nil
        if let groups, screenGroups != groups { screenGroups = groups }
    }

    /// Holds the publication of ``screens`` until ``publishHeldScreens()`` (``DaemonStore/withOverlayLifted(writer:snapshot:_:)``).
    func holdScreens() {
        if screensBeforeHold == nil { screensBeforeHold = screenList }
    }

    /// Publishes the held screens once, when they are not the same screens in the same order as when held.
    func publishHeldScreens() {
        guard let before = screensBeforeHold else { return }
        screensBeforeHold = nil
        if !before.elementsEqual(screenList, by: ===) { screens = screenList; rowChanged() } // the setter sees the list it already holds
    }

    func setName(_ value: String) { if name != value { name = value } }
    func setColor(_ value: String?) { if color != value { color = value } }
    func setGroup(_ value: WorkspaceGroupID?) { if group != value { group = value } }

    /// Moves `screen` to `index` (a `screen-changed` delta whose index differs).
    func moveScreen(_ screen: ScreenModel, to index: Int) {
        guard let from = screens.firstIndex(where: { $0 === screen }) else { return }
        let target = min(max(index, 0), screens.count - 1)
        guard from != target else { return }
        var reordered = screens
        reordered.remove(at: from)
        reordered.insert(screen, at: target)
        screens = reordered
    }
}
