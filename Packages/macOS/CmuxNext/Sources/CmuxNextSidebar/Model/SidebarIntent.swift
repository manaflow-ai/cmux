public import CmuxNextDesign
public import Foundation

/// User intents emitted by the sidebar. The App layer forwards them to the
/// owning daemon; `SidebarModel.apply(_:)` applies them locally (optimistic
/// update and the standalone mock).
public nonisolated enum SidebarIntent: Hashable, Sendable {
    /// Activate a workspace (the selection's primary item).
    case select(WorkspaceID)
    /// Show one of a workspace's tabs (a row of its hover card).
    case selectTab(workspace: WorkspaceID, tab: TabID)
    /// Close one of a workspace's tabs (a row's ✕ on its hover card); the card stays open.
    case closeTab(workspace: WorkspaceID, tab: TabID)
    /// Open a port the workspace's terminals serve (a port row of its hover card): `url` ("http://localhost:5173/", read as `label`,
    /// `WorkspacePortLinks`) in a browser tab of that workspace, through its own daemon's `workspace.open_url`. A
    /// workspace on another machine reaches that machine's localhost the way each of its browser tabs does. No local change.
    case openPort(workspace: WorkspaceID, url: String, label: String)
    /// Move workspaces, in tree order, to a position. Covers reorder, moving
    /// into or out of groups, pinning, and unpinning.
    case reorder([WorkspaceID], to: DropPosition)
    /// Append workspaces to a group.
    case move([WorkspaceID], toGroup: GroupID)
    /// Move a group within its section. `index` excludes the group itself.
    case reorderGroup(GroupID, index: Int)
    /// Create a group holding the given workspaces. The UI mints the id.
    /// The group forms where `anchor` is (a row dropped onto another forms
    /// it at the target row), else at the first workspace in tree order.
    /// `collapsed` restores a group folded (undo of Ungroup). `index`, a
    /// section node index counted without the joining workspaces, places it
    /// instead (`Int.max`: last); New Workspace in New Group forms it at its
    /// final slot that way, never at the new row's slot first (cx-f6i7).
    case createGroup(GroupID, name: String, color: GroupTint, workspaces: [WorkspaceID], anchor: WorkspaceID? = nil, collapsed: Bool = false,
                     index: Int? = nil)
    case renameGroup(GroupID, String)
    /// The group's name editor closed (commit or cancel). The App removes a
    /// group made with no member that is still empty (cx-rcby). No local change.
    case groupEditorEnded(GroupID)
    case setGroupColor(GroupID, GroupTint)
    /// Dissolve a group, leaving its workspaces in place.
    case ungroup(GroupID)
    /// Pin (save) or unpin a group.
    case setGroupPinned(GroupID, Bool)
    /// Set a group's icon to the shared icon string (one emoji or an SF
    /// Symbol name); nil removes it.
    case setGroupIcon(GroupID, String?)
    /// Close every workspace in the group. A pinned group stays as an empty,
    /// collapsed saved group; an unpinned one disappears.
    case closeGroup(GroupID)
    /// Reopen an empty pinned group. Sent when a command goes to one (Go to
    /// Workspace, Next and Previous Workspace Group), never by a click or
    /// Space on its header: those fold or open it. Nothing restores
    /// workspaces for it yet; the sidebar applies no local change.
    case openGroup(GroupID)
    case toggleCollapse(CollapseTarget)
    case close([WorkspaceID])
    case rename(WorkspaceID, String)
    /// Set a swatch color (nil restores the default symbol icon).
    case setColor([WorkspaceID], GroupColor?)
    case setIcon([WorkspaceID], WorkspaceIcon)
    case setPinned([WorkspaceID], Bool)
    /// The row's speaker was clicked: mute the workspace's tabs that play
    /// sound, or unmute its muted tabs (`SidebarWorkspaceAudio`). No local change.
    case toggleWorkspaceAudio(WorkspaceID)
    /// New workspace on a machine (nil = the machine of the active workspace,
    /// else local), optionally inside a group.
    case newWorkspace(machine: MachineID?, group: GroupID?)
    /// View a connected Cloud or Mac machine's screen from its visible header.
    case viewScreen(MachineID)
    /// Share This Mac's screen from the visible local machine header.
    case shareScreen(MachineID)
    /// Show another profile in this window (dot click, swipe).
    case switchProfile(ProfileKey)
    /// Create a profile (the bar's "+").
    case newProfile
    /// Move a profile to an insertion index (dot drag).
    case reorderProfile(ProfileKey, index: Int)
    /// Open a space in a new window (a dot dragged out of the window; spaces-overhaul-DESIGN.md rule 4).
    case openProfileInNewWindow(ProfileKey)
    /// Run an item of a pinned section (a built-in's action, a pinned
    /// workspace). plans/cmux-next/sidebar-sections.md
    case activateItem(LayoutItemID, opensWorkspace: Bool = false)
    /// The update card's button: install the staged update and relaunch
    /// (`SidebarModel.updateCard`).
    case installUpdate
    /// The sidebar footer's Update Available button: download the found update (it then asks before
    /// relaunching on the update card).
    case downloadUpdate
    /// The update card's Automatic Updates switch.
    case setAutomaticUpdates(Bool)
    /// A link in the update card's popover (a pull request, the release notes).
    case openUpdateLink(URL)
    /// The update card's "See all changes": the What's New page for the
    /// staged update (cx-7rone).
    case openUpdateChanges
    /// A notice card button (`SidebarModel.noticeCard`): the card's id and
    /// the action's id (a tip's Try It, an update's Update).
    case noticeAction(card: String, action: String)
    /// A notice card's x.
    case dismissNotice(String)
    /// The "cmux Updated!" card's "See What's New" row (`updates.whatsNew`).
    case openWhatsNew
    /// The "cmux Updated!" card's x: this version is seen.
    case dismissUpdated
    /// A Now Playing card control (cx-ouoxo), for the App's Now Playing source.
    case nowPlaying(SidebarNowPlayingCommand)
    /// The Now Playing card's x (u2437): the App runs `nowPlaying.hideCard`, which hides the card
    /// until other media starts.
    case hideNowPlayingCard
    /// Change the section layout; the App sends it to the workspace store.
    case layout(SidebarLayoutOp)
    /// Workspace rows dropped on a top section (the pinned tiles or the top
    /// rows) at `index`: the App adds each there as a layout item
    /// (drop-to-pin, PINNED-ITEMS-END-TO-END P2). No local change.
    case dropOnLayoutSection([WorkspaceID], section: LayoutSectionID, index: Int)
    /// Collapse or expand a titled section (client view state).
    case toggleLayoutSection(LayoutSectionID)
    /// Edit mode's Add Items: the App opens App Store Features (its Sidebar cards; the Sidebar filter comes with #22903).
    case addItems
}

extension SidebarIntent {
    /// Whether the intent can change the sidebar's row structure or layout.
    ///
    /// `SidebarModel.send(_:)` uses this shared classification for direct sidebar
    /// controls, so every successfully forwarded structural reply keeps the
    /// user's animation eligibility. Selection, no-op commands, and presentation
    /// or card actions intentionally remain calm/background intents.
    var changesSidebarStructure: Bool {
        switch self {
        case .reorder, .move, .reorderGroup, .createGroup, .ungroup, .setGroupPinned,
             .closeGroup, .toggleCollapse, .close, .setPinned, .newWorkspace,
             .layout, .dropOnLayoutSection, .toggleLayoutSection:
            true
        default:
            false
        }
    }
}
