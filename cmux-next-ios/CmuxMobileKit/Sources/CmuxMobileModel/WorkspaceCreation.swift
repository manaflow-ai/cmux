import Foundation
import Observation

/// What a new workspace starts with.
public enum NewWorkspaceStart: Hashable, Sendable {
    /// The Mac's default: one terminal (cmux-tui `new-workspace`).
    case terminal
    /// An agent chat for a harness (`claude`, `codex`); "" is the Mac's default agent
    /// (New Agent Chat in a folder: a workspace whose only tab is the chat).
    case agent(String)
    /// A browser tab.
    case browser
}

/// What a plain tap on New Workspace starts, and in which folder (nil: the Mac's default).
public struct NewWorkspaceTap: Hashable, Sendable {
    public var start: NewWorkspaceStart
    public var directory: String?
    public init(start: NewWorkspaceStart, directory: String?) {
        self.start = start
        self.directory = directory
    }
    /// The tap opens an agent chat (else a terminal).
    public var opensAgentChat: Bool { if case .agent = start { true } else { false } }
}

/// One request to create a workspace.
public struct NewWorkspaceRequest: Hashable, Sendable {
    public var macID: String
    /// The working directory, or nil for the Mac's default (its home).
    public var directory: String?
    public var start: NewWorkspaceStart
    /// Where it goes in the Mac's sidebar once the Mac lists it (nil: where the Mac puts it).
    public var placement: NewWorkspacePlacement?
    /// New Task: the first message the agent gets, and the model it runs (an `.agent` start only).
    public var task: AgentTask?
    /// This creation's own key, a lowercase UUID: the new workspace's key on the Mac and the
    /// name of its create, so every send of it (a resend over a link that came back, Retry)
    /// is answered with the one workspace the first that arrived made, never a second.
    public var creationKey: String

    public init(macID: String, directory: String? = nil, start: NewWorkspaceStart = .terminal,
                placement: NewWorkspacePlacement? = nil, task: AgentTask? = nil,
                creationKey: String = UUID().uuidString.lowercased()) {
        self.macID = macID
        self.directory = directory
        self.start = start
        self.placement = placement
        self.task = task
        self.creationKey = creationKey
    }
}

/// The Mac's New Workspace Above / Below / at Top / at Bottom (`WorkspaceVerbActionCatalog`) and
/// New Workspace in Group (`workspaceGroup.newWorkspace`): where a new workspace goes in the
/// Mac's sidebar. The phone makes it, then places it with the moves its row menu already sends
/// (`workspace.place` into the group, `set-personal-workspace {index}` beside the row).
public enum NewWorkspacePlacement: Hashable, Sendable {
    /// Right above the workspace with this id, in its group when it has one.
    case above(String)
    /// Right below it.
    case below(String)
    /// The first place of the Mac's sidebar (after its pinned rows).
    case top
    /// The last place.
    case bottom
    /// At the end of this group.
    case inGroup(MacWorkspaceGroup)

    /// The Mac's menu title.
    public var title: String {
        switch self {
        case .above: String(localized: "mobile.workspaces.menu.newAbove", defaultValue: "New Workspace Above", bundle: .module)
        case .below: String(localized: "mobile.workspaces.menu.newBelow", defaultValue: "New Workspace Below", bundle: .module)
        case .top: String(localized: "mobile.workspaces.menu.newAtTop", defaultValue: "New Workspace at Top", bundle: .module)
        case .bottom: String(localized: "mobile.workspaces.menu.newAtBottom", defaultValue: "New Workspace at Bottom", bundle: .module)
        case .inGroup: String(localized: "mobile.workspaces.menu.newInGroup", defaultValue: "New Workspace in Group", bundle: .module)
        }
    }

    public var systemImage: String {
        switch self {
        case .above: "arrow.up.square"
        case .below: "arrow.down.square"
        case .top: "arrow.up.to.line"
        case .bottom: "arrow.down.to.line"
        case .inGroup: "plus.rectangle.on.folder"
        }
    }
}

/// The creation choices a backend supports on one Mac. The long-press menu
/// shows only these; everything else is hidden.
public struct WorkspaceCreationOptions: Hashable, Sendable {
    /// The phone may pick the working directory (recent directories).
    public var directories: Bool
    /// Agent harnesses that can be the first tab.
    public var agents: [String]
    /// A browser tab can be the first tab.
    public var browser: Bool
    /// Clone a git repository into the new workspace.
    public var cloneFromGit: Bool
    /// A plain tap reuses the last directory used here (else the Mac's default folder).
    public var tapUsesLastDirectory: Bool
    /// An agent chat may start in any folder of the Mac (the Mac's daemon judges it at the first
    /// send), not only in one of its workspace folders: Browse Folders… offers New Agent Chat.
    public var agentsInAnyFolder: Bool

    public init(directories: Bool = false, agents: [String] = [], browser: Bool = false, cloneFromGit: Bool = false,
                tapUsesLastDirectory: Bool = true, agentsInAnyFolder: Bool = false) {
        self.directories = directories
        self.agents = agents
        self.browser = browser
        self.cloneFromGit = cloneFromGit
        self.tapUsesLastDirectory = tapUsesLastDirectory
        self.agentsInAnyFolder = agentsInAnyFolder
    }

    /// Only the default (a terminal in the Mac's home).
    public static let basic = WorkspaceCreationOptions()
}

/// A refusal the user sees ("Couldn't create a workspace on <Mac>: <message>").
public struct WorkspaceCreationError: Error, Hashable, Sendable, LocalizedError {
    public var message: String
    /// The message is written for the person (the phone's own words, or the Mac's
    /// reason it shows them too), so a toast shows it as is.
    public var isForPerson: Bool
    /// New Task in a terminal: the agent's command may already run on the Mac (it was typed,
    /// or its reply was lost), so the task is never handed back to be started again.
    public var mayHaveStarted: Bool
    /// What kind of failure the phone knows this is, when it says it in its own words
    /// (``WorkspaceCreationNotice``); nil for the Mac's own refusal.
    public var kind: Kind?
    /// Trying the same creation again can't make a second workspace: it is keyed (the Mac
    /// answers a repeat with the workspace the first one made), or nothing reached the Mac.
    public var retrySafe: Bool
    /// The Mac refused the chat's start for its folder's trust: the question the person can answer
    /// here (``WorkspaceCreator/askingTrust(_:)``), as the Mac's pane asks it.
    public var trustAsk: FolderTrustAsk?

    public enum Kind: String, Hashable, Sendable {
        /// The link to the Mac dropped, or its answer never came, and didn't come back in time.
        case lostConnection
        /// No link to the Mac when the creation started, and none came in time.
        case notConnected
        /// The Mac was busy (its workspace list was locked, or this iPhone's requests were queued).
        case macBusy
    }

    public init(_ message: String, isForPerson: Bool = false, mayHaveStarted: Bool = false,
                kind: Kind? = nil, retrySafe: Bool = false, trustAsk: FolderTrustAsk? = nil) {
        self.message = message
        self.isForPerson = isForPerson
        self.mayHaveStarted = mayHaveStarted
        self.kind = kind
        self.retrySafe = retrySafe
        self.trustAsk = trustAsk
    }
    public var errorDescription: String? { message }
}

/// What the person reads when a new workspace fails, and whether Retry is offered: one pure
/// mapping from the failure, so the toast, its tests and the logs agree (ShellModel shows it).
public struct WorkspaceCreationNotice: Hashable, Sendable {
    /// The first line: what didn't happen, on which Mac.
    public var title: String
    /// The second line: why, in plain words, or what to do; nil when the title says it all.
    public var detail: String?
    /// Retry is offered: trying again can work and can't make a second workspace.
    public var offersRetry: Bool

    public init(title: String, detail: String? = nil, offersRetry: Bool = false) {
        self.title = title
        self.detail = detail
        self.offersRetry = offersRetry
    }

    /// The Mac's own words that mean it was busy (the daemon's registry lock, hostd's queue).
    static let busyMarkers = ["database is locked", "database is busy", "too many pending"]

    /// The notice for a failed new workspace on `mac` (its name). `error` is what the creation
    /// threw, `message` the person's words for it (``UserFacingError``), `taskPlace` where a
    /// refused New Task went.
    public static func make(mac: String, message: String, error: WorkspaceCreationError?,
                            taskPlace: WorkspaceCreator.RefusedTaskPlace?) -> WorkspaceCreationNotice {
        switch taskPlace {
        case .composer:
            return WorkspaceCreationNotice(title: String(localized: "mobile.workspaceCreation.task.composer",
                defaultValue: "Couldn't start the task on \(mac). It's back in New Task.", bundle: .module))
        case .drafts:
            return WorkspaceCreationNotice(title: String(localized: "mobile.workspaceCreation.task.drafts",
                defaultValue: "Couldn't start the task on \(mac). It's saved in Drafts.", bundle: .module))
        case .mayHaveStarted:
            return WorkspaceCreationNotice(title: String(localized: "mobile.workspaceCreation.task.mayHaveStarted",
                defaultValue: "The task may have started on \(mac). Check its workspaces before starting it again.", bundle: .module))
        case nil: break
        }
        let title = failedTitle(mac: mac)
        let retrySafe = error?.retrySafe == true
        let lowered = message.lowercased()
        let kind = error?.kind ?? (busyMarkers.contains { lowered.contains($0) } ? .macBusy : nil)
        switch kind {
        case .lostConnection:
            return WorkspaceCreationNotice(title: title, detail: String(localized: "mobile.workspaceCreation.lostConnection",
                defaultValue: "The connection to \(mac) dropped before it answered.", bundle: .module), offersRetry: retrySafe)
        case .notConnected:
            return WorkspaceCreationNotice(title: title, detail: String(localized: "mobile.workspaceCreation.notConnected",
                defaultValue: "This iPhone isn't connected to \(mac) right now.", bundle: .module), offersRetry: retrySafe)
        case .macBusy:
            return WorkspaceCreationNotice(title: title, detail: String(localized: "mobile.workspaceCreation.macBusy",
                defaultValue: "\(mac) was busy and didn't make it.", bundle: .module), offersRetry: retrySafe)
        case nil:
            break
        }
        // The Mac's own words: written for the person, said as is; else said only when they read
        // as a sentence (never a code or a dump).
        let said = String(localized: "mobile.workspaceCreation.macSaid", defaultValue: "\(mac) said: \(message)", bundle: .module)
        let reason = error?.isForPerson == true ? message : (UserFacingError.isProse(message) ? said : nil)
        return WorkspaceCreationNotice(title: title, detail: reason, offersRetry: false)
    }

    /// The first line of every failed new workspace on `mac` (its name).
    public static func failedTitle(mac: String) -> String {
        String(localized: "mobile.workspaceCreation.failed", defaultValue: "Couldn't create a workspace on \(mac)", bundle: .module)
    }

    /// Retry tapped, but the creation it would send again is gone (the Mac isn't linked now).
    public static var retryUnavailable: String {
        String(localized: "mobile.workspaceCreation.retryUnavailable",
               defaultValue: "Couldn't retry: the Mac isn't connected", bundle: .module)
    }
}

/// Why a new tab can't be made on a Mac right now: only what the phone physically can't do (no
/// link, the workspace not listed yet), never a phone-only rule. The strip's (+) stays shown and
/// a tap says this instead of making a tab.
public enum NewTabBlock: Hashable, Sendable {
    /// No link to the Mac and nothing dialing it.
    case notConnected
    /// The link is down and being redialed.
    case reconnecting
    /// The Mac's presence says it is offline.
    case offline
    /// The link is up but the Mac's list for this workspace isn't served yet.
    case loading
    /// The account's session was revoked; nothing redials until sign-in.
    case signedOut
}

/// A tab the phone can open in a workspace on its Mac.
public enum NewTabKind: Hashable, Sendable {
    case terminal
    /// An agent chat: the Mac's default agent, or a chosen harness and model.
    case agent(AgentChatStart)
    case browser

    /// The same kind, whatever agent or model it starts (for "is this kind offered").
    public var family: String {
        switch self {
        case .terminal: "terminal"
        case .agent: "agent"
        case .browser: "browser"
        }
    }
}

/// A tab group change from a tab's menu, in the Mac's words (its tab menu and
/// `TabGroupActionCatalog`): every one acts on the tab's own group except `create` and `add`.
public enum TabGroupEdit: Hashable, Sendable {
    /// New Tab Group: a group of this tab alone (`create-tab-group`).
    case create
    /// Add Tab to Group…: into a group of the same workspace (`add-tabs-to-tab-group`).
    case add(group: String)
    /// Remove Tab from Group (`remove-tabs-from-tab-group`).
    case remove
    /// Rename Tab Group… (`update-tab-group {name}`).
    case rename(String)
    /// Ungroup Tabs: the group goes, its tabs stay (`ungroup-tab-group`).
    case ungroup
    /// Close Tab Group: closes every tab in it (`close-tab-group`).
    case close
    /// Pin Group: saves it on the Mac so it can be reopened (`save-tab-group`).
    case save
    /// Unpin Group (`unsave-tab-group`).
    case unsave
    /// Set Tab Group Color…: one of the Mac's group colors (`update-tab-group {color}`).
    case setColor(String)
    /// Set Tab Group Icon… (an SF Symbol or one emoji) or, with nil, Remove Tab Group Icon
    /// (`update-tab-group {icon}`, null removes it).
    case setIcon(String?)
    /// Collapse Tab Group / Expand Tab Group (`update-tab-group {collapsed}`).
    case setCollapsed(Bool)
    /// Move Tab Group Left / Right: past the neighboring tab or group in its pane (`move-tab-group`).
    case moveLeft
    case moveRight
    /// Move Tab Group to New Split: a new pane on that side of the group's pane (`move-tab-group-to-split`).
    case moveToSplit(TabGroupEdge)
    /// Move Tab Group to New Column (`move-tab-group-to-column`).
    case moveToColumn
    /// Move Tab Group to New Workspace (`move-tab-group-to-new-workspace`).
    case moveToNewWorkspace
    /// Move Tab Group to Workspace…: into that workspace's shown pane, at its end (`move-tab-group`).
    case moveToWorkspace(String)

    /// The Mac's menu title, in the phone's language (the Mac's own translations).
    public var title: String {
        switch self {
        case .create: String(localized: "mobile.tabGroup.menu.create", defaultValue: "New Tab Group", bundle: .module)
        case .add: String(localized: "mobile.tabGroup.menu.add", defaultValue: "Add Tab to Group…", bundle: .module)
        case .remove: String(localized: "mobile.tabGroup.menu.remove", defaultValue: "Remove Tab from Group", bundle: .module)
        case .rename: String(localized: "mobile.tabGroup.menu.rename", defaultValue: "Rename Tab Group…", bundle: .module)
        case .ungroup: String(localized: "mobile.tabGroup.menu.ungroup", defaultValue: "Ungroup Tabs", bundle: .module)
        case .close: String(localized: "mobile.tabGroup.menu.close", defaultValue: "Close Tab Group", bundle: .module)
        case .save: String(localized: "mobile.tabGroup.menu.save", defaultValue: "Pin Group", bundle: .module)
        case .unsave: String(localized: "mobile.tabGroup.menu.unsave", defaultValue: "Unpin Group", bundle: .module)
        case .setColor: String(localized: "mobile.tabGroup.menu.setColor", defaultValue: "Set Tab Group Color…", bundle: .module)
        case .setIcon(let icon): icon == nil ? String(localized: "mobile.tabGroup.menu.clearIcon", defaultValue: "Remove Tab Group Icon", bundle: .module) : String(localized: "mobile.tabGroup.menu.setIcon", defaultValue: "Set Tab Group Icon…", bundle: .module)
        case .setCollapsed(let collapsed): collapsed ? String(localized: "mobile.tabGroup.menu.collapse", defaultValue: "Collapse Tab Group", bundle: .module) : String(localized: "mobile.tabGroup.menu.expand", defaultValue: "Expand Tab Group", bundle: .module)
        case .moveLeft: String(localized: "mobile.tabGroup.menu.moveLeft", defaultValue: "Move Tab Group Left", bundle: .module)
        case .moveRight: String(localized: "mobile.tabGroup.menu.moveRight", defaultValue: "Move Tab Group Right", bundle: .module)
        case .moveToSplit: String(localized: "mobile.tabGroup.menu.moveToSplit", defaultValue: "Move Tab Group to New Split", bundle: .module)
        case .moveToColumn: String(localized: "mobile.tabGroup.menu.moveToColumn", defaultValue: "Move Tab Group to New Column", bundle: .module)
        case .moveToNewWorkspace: String(localized: "mobile.tabGroup.menu.moveToNewWorkspace", defaultValue: "Move Tab Group to New Workspace", bundle: .module)
        case .moveToWorkspace: String(localized: "mobile.tabGroup.menu.moveToWorkspace", defaultValue: "Move Tab Group to Workspace…", bundle: .module)
        }
    }

    /// A stable menu-item id: the English title, whatever language the row is drawn in (the drawer's kept
    /// rows and UI tests find rows by it).
    public var menuID: String {
        switch self {
        case .create: "New Tab Group"
        case .add: "Add Tab to Group…"
        case .remove: "Remove Tab from Group"
        default: title
        }
    }

    /// Moves the whole group somewhere else (a split, column or workspace); its tabs stay together.
    public var movesGroup: Bool {
        switch self {
        case .moveLeft, .moveRight, .moveToSplit, .moveToColumn, .moveToNewWorkspace, .moveToWorkspace: true
        default: false
        }
    }
}

/// The side of the group's pane that Move Tab Group to New Split opens a pane on (the Mac's
/// direction argument), named as the phone's split menus name it.
public enum TabGroupEdge: String, Hashable, Sendable, CaseIterable, Identifiable {
    case right, left, up, down
    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .right: String(localized: "mobile.direction.toTheRight", defaultValue: "To the Right", bundle: .module)
        case .left: String(localized: "mobile.direction.toTheLeft", defaultValue: "To the Left", bundle: .module)
        case .up: String(localized: "mobile.direction.above", defaultValue: "Above", bundle: .module)
        case .down: String(localized: "mobile.direction.below", defaultValue: "Below", bundle: .module)
        }
    }

    /// The daemon's `edge` (`PaneEdge`).
    public var wire: String {
        switch self {
        case .right: "right"
        case .left: "left"
        case .up: "top"
        case .down: "bottom"
        }
    }

    public var systemImage: String {
        switch self {
        case .right: "rectangle.righthalf.inset.filled"
        case .left: "rectangle.lefthalf.inset.filled"
        case .up: "rectangle.tophalf.inset.filled"
        case .down: "rectangle.bottomhalf.inset.filled"
        }
    }
}

/// A tab group saved on the Mac (its Pin Group), as Reopen Saved Tab Group… and Delete
/// Saved Tab Group… list it (`list-saved-tab-groups`).
public struct SavedTabGroup: Hashable, Sendable, Identifiable {
    public var id: String
    /// Empty: the Mac shows the color only.
    public var name: String
    public var color: String
    public var terminals: Int
    public var browsers: Int
    /// A live group is linked to it: the Mac refuses to reopen it ("the saved group is already open").
    public var isOpen: Bool

    public init(id: String, name: String = "", color: String = "grey", terminals: Int = 0, browsers: Int = 0, isOpen: Bool = false) {
        self.id = id
        self.name = name
        self.color = color
        self.terminals = terminals
        self.browsers = browsers
        self.isOpen = isOpen
    }

    /// The group's name, else its color ("Red group"), as the Mac's own groups read.
    public var displayName: String { WorkspaceTab.TabGroupRef(id: id, name: name, color: color).displayName }

    /// What reopening it brings back: "2 terminals, 1 browser tab".
    public var summary: String {
        var parts: [String] = []
        if terminals > 0 { parts.append(String(localized: "mobile.tabGroup.terminals", defaultValue: "\(terminals) terminals", bundle: .module)) }
        if browsers > 0 { parts.append(String(localized: "mobile.tabGroup.browserTabs", defaultValue: "\(browsers) browser tabs", bundle: .module)) }
        if parts.isEmpty { return String(localized: "mobile.tabGroup.noTabs", defaultValue: "No tabs", bundle: .module) }
        return parts.joined(separator: String(localized: "mobile.tabGroup.summarySeparator", defaultValue: ", ", bundle: .module))
    }
}

/// Reopen Saved Tab Group… / Delete Saved Tab Group… (the Mac's `TabGroupActionCatalog`).
public enum SavedTabGroupAction: String, Hashable, Sendable, Identifiable {
    case reopen, delete
    public var id: String { rawValue }

    /// The Mac's menu title.
    public var title: String {
        switch self {
        case .reopen: String(localized: "mobile.tabGroup.menu.reopenSaved", defaultValue: "Reopen Saved Tab Group…", bundle: .module)
        case .delete: String(localized: "mobile.tabGroup.menu.deleteSaved", defaultValue: "Delete Saved Tab Group…", bundle: .module)
        }
    }

    /// A stable menu-item id: the English title, whatever language the row is drawn in.
    public var menuID: String {
        switch self {
        case .reopen: "Reopen Saved Tab Group…"
        case .delete: "Delete Saved Tab Group…"
        }
    }

    /// The chooser's title (the menu title without its ellipsis, when it has one).
    public var sheetTitle: String { title.hasSuffix("…") ? String(title.dropLast()) : title }

    /// The Mac's refusal of a reopen whose group is already open (`savedGroupAlreadyOpen`).
    public static var alreadyOpen: String { String(localized: "mobile.tabGroup.menu.savedAlreadyOpen", defaultValue: "The saved group is already open.", bundle: .module) }
    /// The Mac's refusal when the record is gone (`savedTabGroupGone`).
    public static var gone: String { String(localized: "mobile.tabGroup.menu.savedGone", defaultValue: "That saved tab group no longer exists.", bundle: .module) }
}

/// Where workspaces are really created: the mock store, or a Mac's daemon.
@MainActor
public protocol WorkspaceCreationBackend: AnyObject {
    /// Whether this backend can create on `macID` right now (online, linked).
    func canCreate(on macID: String) -> Bool
    /// What the long-press menu may offer on `macID`.
    func options(on macID: String) -> WorkspaceCreationOptions
    /// Creates the workspace. `placeholder` is the optimistic row already in
    /// the list; return the real workspace (the placeholder itself when the
    /// backend keeps its ids).
    func create(_ request: NewWorkspaceRequest, placeholder: Workspace) async throws -> Workspace
    /// Whether this backend can rename and close workspaces on `macID` now.
    func canManage(on macID: String) -> Bool
    /// Renames a workspace on its Mac.
    func rename(_ workspace: Workspace, to title: String) async throws
    /// Closes a workspace on its Mac.
    func close(_ workspace: Workspace) async throws
    /// Duplicate Workspace: a new workspace on the Mac with the same screens, columns, splits,
    /// terminals (each a new shell in its tab's folder), color and icon, and, with `browsers`,
    /// the same web pages (Duplicate Workspace Without Browser Tabs leaves them out). Returns
    /// it once the Mac lists it.
    func duplicate(_ workspace: Workspace, browsers: Bool) async throws -> Workspace
    /// The tabs the phone may open in a workspace on `macID` now (none: the
    /// new-tab menu says why instead of making a tab the Mac never sees).
    func tabKinds(on macID: String) -> [NewTabKind]
    /// Tab kinds the phone shows but can't open on `macID` now, each with why (an
    /// older Mac without browser streaming, agents not connected yet).
    func unavailableTabKinds(on macID: String) -> [(kind: NewTabKind, reason: String)]
    /// Why no new tab can be made on `macID` now (nil: it can). Asked when (+) is tapped with
    /// no kind to offer; a link left idle is redialed by the asking.
    func newTabBlock(on macID: String) -> NewTabBlock?
    /// The Mac's agents and models for a new agent chat, with what the Mac can't run now.
    func agentCatalog(on macID: String) async throws -> AgentCatalog
    /// Opens a tab on the Mac and returns it once the Mac lists it.
    func createTab(_ kind: NewTabKind, in workspace: Workspace) async throws -> WorkspaceTab
    /// Closes a tab on the Mac.
    func closeTab(_ tab: WorkspaceTab, in workspace: Workspace) async throws
    /// The foreground programs other than the login shell in `tabs`' terminals, read from
    /// the Mac (`process-info`), unique and sorted; a terminal that does not answer in
    /// time counts as idle, as on the Mac.
    func runningPrograms(of tabs: [WorkspaceTab], in workspace: Workspace) async -> [String]
    /// Whether tabs can be renamed, duplicated and moved on `macID` now.
    func canEditTabs(on macID: String) -> Bool
    /// Renames a tab on the Mac (the phone never sends an empty name).
    func renameTab(_ tab: WorkspaceTab, in workspace: Workspace, to title: String) async throws
    /// Opens a copy of a tab next to it on the Mac (a terminal in its pane's folder,
    /// the same page in a browser tab) and returns it once the Mac lists it.
    func duplicateTab(_ tab: WorkspaceTab, in workspace: Workspace) async throws -> WorkspaceTab
    /// The Mac's New Tab of the Same Kind, New Tab to the Right, New Tab at Start and New Tab
    /// at End: a new tab of `tab`'s kind in its pane, at `position`. Returns it once listed.
    func newTab(besides tab: WorkspaceTab, at position: NewTabPosition, in workspace: Workspace) async throws -> WorkspaceTab
    /// The Mac's Clear Tab Name: the tab shows the title its program or page gives it again.
    func clearTabName(_ tab: WorkspaceTab, in workspace: Workspace) async throws
    /// A page's link that opens a new tab or window (`rb.open_tab`: `target=_blank`,
    /// `window.open`, the page menu's Open Link in New Tab): a browser tab at `url` in the
    /// pane of `tab`, the page that asked, returned once the Mac lists it.
    func openBrowserTab(_ url: URL, besides tab: WorkspaceTab, in workspace: Workspace) async throws -> WorkspaceTab
    /// A web link tapped in a terminal: a cmux browser tab at `url` beside the terminal, in its
    /// pane, as the Mac's Cmd-click opens it (`new-browser-tab {url, pane}`). Returns the tab
    /// once the Mac lists it. Only `http` and `https` links reach the Mac.
    func openLink(_ url: URL, besides tab: WorkspaceTab, in workspace: Workspace) async throws -> WorkspaceTab
    /// Moves a tab to the place of `target` (its pane and position there).
    func moveTab(_ tab: WorkspaceTab, to target: WorkspaceTab, in workspace: Workspace) async throws
    /// Move Tab to Workspace… (`destination`) or Move Tab to New Workspace (nil, named as the
    /// Mac names it). Returns the workspace the tab is in now, once the Mac lists it.
    func moveTab(_ tab: WorkspaceTab, from workspace: Workspace, toWorkspace destination: Workspace?) async throws -> Workspace?
    /// Restart Shell Here: a terminal tab whose shell ended gets a new shell on the Mac,
    /// under the same tab (`restart-tab`).
    func restartShell(_ tab: WorkspaceTab, in workspace: Workspace) async throws
    /// Pin Tab / Unpin Tab.
    func setTabPinned(_ tab: WorkspaceTab, in workspace: Workspace, pinned: Bool) async throws
    /// A tab group change (`TabGroupEdit`).
    func editTabGroup(_ edit: TabGroupEdit, tab: WorkspaceTab, in workspace: Workspace) async throws
    /// The chat menu's Fork: a copy of the chat in a new tab beside it, returned once the Mac lists it.
    func forkAgentChat(_ tab: WorkspaceTab, in workspace: Workspace) async throws -> WorkspaceTab
    /// Edit and Resend of an earlier prompt: a copy of the chat through the turn whose
    /// `turn_result` is record `seq` (acpmux `acp.session.fork {throughSeq}`), in a new tab
    /// beside it, returned once the Mac lists it.
    func forkAgentChat(_ tab: WorkspaceTab, through seq: Int, in workspace: Workspace) async throws -> WorkspaceTab
    /// The chat menu's Archive: the chat is archived on the Mac and its tab closes.
    func archiveAgentChat(_ tab: WorkspaceTab, in workspace: Workspace) async throws
    /// The tab groups saved on `macID` (`list-saved-tab-groups`), each marked open when a live
    /// group links to it.
    func savedTabGroups(on macID: String) async throws -> [SavedTabGroup]
    /// Reopen Saved Tab Group…: the Mac reopens the saved group in `tab`'s pane
    /// (`reopen-saved-tab-group {saved, pane}`): its terminals as new shells in their saved
    /// folders (or the same terminal while it still runs), its browser tabs at their pages.
    func reopenSavedTabGroup(_ saved: SavedTabGroup, besides tab: WorkspaceTab, in workspace: Workspace) async throws
    /// Delete Saved Tab Group…: the record goes; an open group stays, unpinned (`delete-saved-tab-group {saved}`).
    func deleteSavedTabGroup(_ saved: SavedTabGroup, on macID: String) async throws
    /// Whether Move Tab Group Left (`forward` false) or Right can move `tab`'s group: not past
    /// its pane's edge or a pinned tab (the Mac's `TabGroupReorder`).
    func canMoveTabGroup(of tab: WorkspaceTab, forward: Bool, in workspace: Workspace) -> Bool
    /// New Tab in Group: a terminal in the group's pane, then into the group (`new-tab`,
    /// `add-tabs-to-tab-group`). Returns it once the Mac lists it.
    func newTabInGroup(of tab: WorkspaceTab, in workspace: Workspace) async throws -> WorkspaceTab
    /// Makes `screen` the workspace's active screen on the Mac, where the phone's new tabs open.
    func selectScreen(_ screen: MacScreen, in workspace: Workspace) async throws
    /// New Screen: a screen with a new terminal (`new-screen`). Returns its tab once the Mac lists it.
    func newScreen(in workspace: Workspace) async throws -> WorkspaceTab
    /// Rename Screen… (`rename-screen`; the phone never sends an empty name).
    func renameScreen(_ screen: MacScreen, in workspace: Workspace, to name: String) async throws
    /// Close Screen: its tabs close and their terminals end, as a tab closed on the phone ends
    /// its terminal (`close-screen {end_terminals}`).
    func closeScreen(_ screen: MacScreen, in workspace: Workspace) async throws
    /// Duplicate Screen: a new screen named as this one, its terminal in the folder of the
    /// screen's shown tab (`new-screen`, `rename-screen`). Returns its tab once the Mac lists it.
    func duplicateScreen(_ screen: MacScreen, in workspace: Workspace) async throws -> WorkspaceTab
    /// New Task: starts sending `task` as the first message of the agent chat this backend
    /// made in `workspace` (`create` of an `.agent` start with a task) and returns; it never
    /// waits for the agent's turn. Throws when nothing could be sent; a later failure goes to
    /// `failed`.
    func sendTask(_ task: AgentTask, in workspace: Workspace, failed: @escaping @MainActor (TaskDeliveryFailure) -> Void) throws
}

extension WorkspaceCreationBackend {
    public func sendTask(_ task: AgentTask, in workspace: Workspace, failed: @escaping @MainActor (TaskDeliveryFailure) -> Void) throws {
        throw WorkspaceCreationError("This Mac can't take a task from here.", isForPerson: true)
    }

    public func forkAgentChat(_ tab: WorkspaceTab, through seq: Int, in workspace: Workspace) async throws -> WorkspaceTab {
        throw WorkspaceCreationError("This Mac can't copy a chat up to an earlier message.", isForPerson: true)
    }

    public func restartShell(_ tab: WorkspaceTab, in workspace: Workspace) async throws {
        throw WorkspaceCreationError("Not connected to this Mac")
    }
    public func canManage(on macID: String) -> Bool { false }
    public func rename(_ workspace: Workspace, to title: String) async throws {
        throw WorkspaceCreationError("Renaming isn't available on this Mac")
    }
    public func close(_ workspace: Workspace) async throws {
        throw WorkspaceCreationError("Closing isn't available on this Mac")
    }
    public func duplicate(_ workspace: Workspace, browsers: Bool) async throws -> Workspace {
        throw WorkspaceCreationError("Duplicating isn't available on this Mac")
    }
    public func tabKinds(on macID: String) -> [NewTabKind] { [] }
    public func unavailableTabKinds(on macID: String) -> [(kind: NewTabKind, reason: String)] { [] }
    public func newTabBlock(on macID: String) -> NewTabBlock? { canManage(on: macID) ? nil : .notConnected }
    public func agentCatalog(on macID: String) async throws -> AgentCatalog {
        throw WorkspaceCreationError("Not connected to this Mac")
    }
    public func createTab(_ kind: NewTabKind, in workspace: Workspace) async throws -> WorkspaceTab {
        throw WorkspaceCreationError("Not connected to this Mac")
    }
    public func closeTab(_ tab: WorkspaceTab, in workspace: Workspace) async throws {
        throw WorkspaceCreationError("Not connected to this Mac")
    }
    public func runningPrograms(of tabs: [WorkspaceTab], in workspace: Workspace) async -> [String] { [] }
    public func canEditTabs(on macID: String) -> Bool { false }
    public func renameTab(_ tab: WorkspaceTab, in workspace: Workspace, to title: String) async throws {
        throw WorkspaceCreationError("Not connected to this Mac")
    }
    public func duplicateTab(_ tab: WorkspaceTab, in workspace: Workspace) async throws -> WorkspaceTab {
        throw WorkspaceCreationError("Not connected to this Mac")
    }
    public func newTab(besides tab: WorkspaceTab, at position: NewTabPosition, in workspace: Workspace) async throws -> WorkspaceTab {
        throw WorkspaceCreationError("Not connected to this Mac")
    }
    public func clearTabName(_ tab: WorkspaceTab, in workspace: Workspace) async throws {
        throw WorkspaceCreationError("Not connected to this Mac")
    }
    public func openBrowserTab(_ url: URL, besides tab: WorkspaceTab, in workspace: Workspace) async throws -> WorkspaceTab {
        throw WorkspaceCreationError("Not connected to this Mac")
    }
    public func openLink(_ url: URL, besides tab: WorkspaceTab, in workspace: Workspace) async throws -> WorkspaceTab {
        throw WorkspaceCreationError("Not connected to this Mac")
    }
    public func moveTab(_ tab: WorkspaceTab, to target: WorkspaceTab, in workspace: Workspace) async throws {
        throw WorkspaceCreationError("Not connected to this Mac")
    }
    public func moveTab(_ tab: WorkspaceTab, from workspace: Workspace, toWorkspace destination: Workspace?) async throws -> Workspace? {
        throw WorkspaceCreationError("Not connected to this Mac")
    }
    public func setTabPinned(_ tab: WorkspaceTab, in workspace: Workspace, pinned: Bool) async throws {
        throw WorkspaceCreationError("Not connected to this Mac")
    }
    public func editTabGroup(_ edit: TabGroupEdit, tab: WorkspaceTab, in workspace: Workspace) async throws {
        throw WorkspaceCreationError("Not connected to this Mac")
    }
    public func forkAgentChat(_ tab: WorkspaceTab, in workspace: Workspace) async throws -> WorkspaceTab {
        throw WorkspaceCreationError("Not connected to this Mac")
    }
    public func archiveAgentChat(_ tab: WorkspaceTab, in workspace: Workspace) async throws {
        throw WorkspaceCreationError("Not connected to this Mac")
    }
    public func savedTabGroups(on macID: String) async throws -> [SavedTabGroup] {
        throw WorkspaceCreationError("Not connected to this Mac")
    }
    public func reopenSavedTabGroup(_ saved: SavedTabGroup, besides tab: WorkspaceTab, in workspace: Workspace) async throws {
        throw WorkspaceCreationError("Not connected to this Mac")
    }
    public func deleteSavedTabGroup(_ saved: SavedTabGroup, on macID: String) async throws {
        throw WorkspaceCreationError("Not connected to this Mac")
    }
    public func canMoveTabGroup(of tab: WorkspaceTab, forward: Bool, in workspace: Workspace) -> Bool { false }
    public func newTabInGroup(of tab: WorkspaceTab, in workspace: Workspace) async throws -> WorkspaceTab {
        throw WorkspaceCreationError("Not connected to this Mac")
    }
    public func selectScreen(_ screen: MacScreen, in workspace: Workspace) async throws {
        throw WorkspaceCreationError("Not connected to this Mac")
    }
    public func newScreen(in workspace: Workspace) async throws -> WorkspaceTab {
        throw WorkspaceCreationError("Not connected to this Mac")
    }
    public func renameScreen(_ screen: MacScreen, in workspace: Workspace, to name: String) async throws {
        throw WorkspaceCreationError("Not connected to this Mac")
    }
    public func duplicateScreen(_ screen: MacScreen, in workspace: Workspace) async throws -> WorkspaceTab {
        throw WorkspaceCreationError("Duplicating screens isn't available on this Mac")
    }
    public func closeScreen(_ screen: MacScreen, in workspace: Workspace) async throws {
        throw WorkspaceCreationError("Not connected to this Mac")
    }
}

/// Recent working directories per Mac, newest first, persisted.
public struct RecentDirectories: @unchecked Sendable {
    private let defaults: UserDefaults
    public static let limit = 5

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private func key(_ macID: String) -> String { "cmuxMobile.workspaces.recentDirectories.\(macID)" }

    public func load(macID: String) -> [String] {
        defaults.stringArray(forKey: key(macID)) ?? []
    }

    public func note(_ directory: String, macID: String) {
        var list = load(macID: macID).filter { $0 != directory }
        list.insert(directory, at: 0)
        defaults.set(Array(list.prefix(Self.limit)), forKey: key(macID))
    }
}

/// Instant workspace creation: a tap inserts an optimistic row, the caller
/// pushes it right away, and the backend confirms (the row becomes the real
/// workspace, and the open screen follows it) or refuses (the row is
/// removed and `onFailure` reports it).
@MainActor
@Observable
public final class WorkspaceCreator {
    public enum Phase: Hashable, Sendable {
        case pending
        /// Created; the real workspace id.
        case created(String)
        case failed(String)
    }

    /// By placeholder id.
    public private(set) var phases: [String: Phase] = [:]
    /// Bumped when a group with no workspace is made or deleted from here: the list reads it, since
    /// such a change leaves the workspaces as they were (an empty group shows as its own header).
    public internal(set) var groupsRevision = 0
    public var backend: any WorkspaceCreationBackend {
        didSet { folders.backend = backend as? any MacFolderBackend }
    }
    /// Browse Folders…: the first-use ask and the browser of a Mac's folders (MacFolderBrowsing.swift).
    public let folders: MacFolderBrowsing
    /// The Mac the next workspace goes to, when it can take one.
    public private(set) var preferredMacID: String?
    /// A creation the Mac refused: the removed placeholder and the reason.
    @ObservationIgnored public var onFailure: (@MainActor (Workspace, String) -> Void)?
    /// Asks the person the Mac's folder trust question for a start it refused (``FolderTrustAsk``).
    /// nil: the refusal shows as it comes (``askingTrust(_:)``).
    @ObservationIgnored public var askTrust: (@MainActor (FolderTrustAsk) async -> FolderTrustAnswer)?
    /// New Task's workspace stands, but its task didn't reach the chat: the workspace, the
    /// task (the shell puts it in that chat's composer) and why.
    @ObservationIgnored public var onTaskNotDelivered: (@MainActor (Workspace, AgentTask, TaskDeliveryFailure) -> Void)?
    /// The placeholder's opening tab became the Mac's real tab (`from`,
    /// `to`): a page the person already opened in it keeps going under the
    /// real id (a streamed browser tab, verify/redial-video.md).
    @ObservationIgnored public var onTabResolved: (@MainActor (_ from: String, _ to: String) -> Void)?
    /// A rename or close the Mac refused: the workspace, what failed
    /// ("Couldn't close cmux") and the reason. The change is already undone.
    @ObservationIgnored public var onManageFailure: (@MainActor (Workspace, String, String) -> Void)?
    /// A group change with no workspace to name (New Workspace Group, an empty group's Delete
    /// Group) the Mac refused: its Mac, what failed and the reason.
    @ObservationIgnored public var onGroupFailure: (@MainActor (String, String, String) -> Void)?
    /// New Workspace was tapped while no Mac can take one: why, in the person's words (the app's toast).
    @ObservationIgnored public var onNewWorkspaceUnavailable: (@MainActor (String) -> Void)?
    @ObservationIgnored let store: AppStore
    @ObservationIgnored private let recents: RecentDirectories
    /// A Mac's workspace folders by activity, kept until the workspaces change
    /// (the New Workspace menu reads them on every list update).
    @ObservationIgnored private var seenCache: (macID: String, revision: Int, pending: Set<String>, directories: [String])?

    /// The Mac's distinct workspace folders, most recent activity first (at
    /// most `limit`): one pass over the workspaces, then a sort of the folders.
    /// A list of this many workspaces reads its recent folders at most once every `seenInterval`
    /// seconds (`seenDirectories`).
    static let seenPacedRows = 1_000
    static let seenInterval: TimeInterval = 1
    @ObservationIgnored private var seenReadAt: TimeInterval = 0

    private func seenDirectories(on macID: String, limit: Int) -> [String] {
        let workspaces = store.workspaces
        let (revision, pending) = (store.workspacesRevision, store.pendingWorkspaceIDs)
        if let cache = seenCache, cache.macID == macID, cache.pending == pending {
            if cache.revision == revision { return cache.directories }
            // A long list on a busy Mac changes every frame (a title, an agent's state), and each
            // change read every row again for a menu's few folders. They are read at most once
            // an interval there; a short list is read on every change, as before.
            if workspaces.count >= Self.seenPacedRows, ProcessInfo.processInfo.systemUptime - seenReadAt < Self.seenInterval {
                return cache.directories
            }
        }
        seenReadAt = ProcessInfo.processInfo.systemUptime
        var newest: [String: Date] = [:]
        for ws in workspaces where ws.macID == macID && !ws.directory.isEmpty && !pending.contains(ws.id) {
            if let known = newest[ws.directory], known >= ws.lastActivityAt { continue }
            newest[ws.directory] = ws.lastActivityAt
        }
        let directories = Array(newest.sorted { $0.value > $1.value }.prefix(limit).map(\.key))
        seenCache = (macID, revision, pending, directories)
        return directories
    }
    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]
    /// The task the New Task composer holds: saved to the drafts list when the composer is left
    /// with something in it, cleared by Start, and given back when its start was refused.
    public var taskDraft = TaskDraft()
    /// The draft each New Task placeholder came from, by placeholder id, until the Mac answers.
    @ObservationIgnored var taskOrigins: [String: TaskDraft] = [:]
    /// Why the Mac refused the task whose draft came back; New Task shows it until the next Start.
    public var taskRefusal: String?
    /// Placeholders of refused tasks and where their task went (the failure toast says so).
    @ObservationIgnored var refusedTasks: [String: RefusedTaskPlace] = [:]
    /// The folder trust questions being asked, by Mac and folder (FolderTrustAsk.swift): every
    /// start refused for the same folder waits on the one answer.
    @ObservationIgnored var openTrustAsks: [String: [CheckedContinuation<FolderTrustAnswer, Never>]] = [:]
    /// New Task drafts kept on the drafts list while their start waits on a trust answer, by
    /// placeholder id (FolderTrustAsk.swift).
    @ObservationIgnored var trustParked: [String: TaskDraft] = [:]
    /// Parked drafts a refusal of one of their agents gave back meanwhile: the list or the
    /// composer keeps them, so they stay when the last agent's wait ends.
    @ObservationIgnored var trustKept: Set<UUID> = []
    /// Each failed creation, by placeholder id, until it is retried: what was asked, the
    /// placeholder it showed as, and what failed (``failureNotice(_:macName:)``, ``retry(_:)``).
    @ObservationIgnored var failures: [String: (request: NewWorkspaceRequest, placeholder: Workspace,
                                                 error: WorkspaceCreationError?, message: String)] = [:]
    /// The saved New Task drafts (the drafts list).
    public let taskDrafts: TaskDraftStore
    /// The task (without its agents) whose draft the composer was given back, while it holds it.
    @ObservationIgnored var restoredTask: TaskDraft?
    /// The last group request of each Mac: group requests go to a Mac one
    /// after another, so the Mac applies quick taps in the order they came.
    @ObservationIgnored var groupRequestTail: [String: Task<Void, Never>] = [:]
    private static let preferredMacKey = "cmuxMobile.workspaces.newMac"

    public init(store: AppStore, backend: any WorkspaceCreationBackend, defaults: UserDefaults = .standard,
                taskDrafts: TaskDraftStore = TaskDraftStore(directory: nil)) {
        self.taskDrafts = taskDrafts
        self.store = store
        self.backend = backend
        folders = MacFolderBrowsing(access: .shared, backend: backend as? any MacFolderBackend)
        self.defaults = defaults
        recents = RecentDirectories(defaults: defaults)
        preferredMacID = defaults.string(forKey: Self.preferredMacKey)
        #if DEBUG
        // UI tests start each scene from a clean setup (the kept one is the last scene's).
        if CommandLine.arguments.contains("-cmux-mobile-fresh-task-setup") {
            for key in [Self.taskSetupKey, Self.taskLaunchKey, Self.agentSettingsKey] { defaults.removeObject(forKey: key) }
        }
        #endif
        // Settings > Folders on Macs takes grants back from the account's Macs.
        folders.knownMacs = { [weak store] in store?.teams.flatMap(\.macs).map(\.id) ?? [] }
        // New Task starts as it was last left: its agents, Mac, folder and Chat or Terminal (a
        // terminal until a chat is chosen); each agent's settings are kept per agent.
        restoreTaskSetup()
    }

    /// The active team's Macs this backend can create on, in team order.
    public var availableMacs: [MacDevice] {
        (store.activeTeam?.listedMacs ?? []).filter { $0.isOnline && backend.canCreate(on: $0.id) }
    }

    /// The preferred Mac when available, else the first available one.
    public var targetMac: MacDevice? {
        let macs = availableMacs
        return macs.first { $0.id == preferredMacID } ?? macs.first
    }

    /// Remembers the Mac new workspaces go to (the menu's Mac picker).
    public func prefer(macID: String) {
        guard preferredMacID != macID else { return }
        preferredMacID = macID
        defaults.set(macID, forKey: Self.preferredMacKey)
    }

    public func options(on macID: String) -> WorkspaceCreationOptions {
        backend.options(on: macID)
    }

    /// Recent directories on a Mac: ones used for new workspaces from this
    /// phone, then the Mac's workspaces by activity. Empty when the backend
    /// cannot choose a directory.
    public func recentDirectories(on macID: String) -> [String] {
        guard options(on: macID).directories else { return [] }
        let used = recents.load(macID: macID)
        let seen = seenDirectories(on: macID, limit: RecentDirectories.limit + used.count)
        var result: [String] = []
        for directory in used + seen where !result.contains(directory) {
            result.append(directory)
        }
        return Array(result.prefix(RecentDirectories.limit))
    }

    /// What a plain tap on New Workspace makes on a Mac (Aziz, 2026-11-17: an agent chat,
    /// not a terminal): a chat with the Mac's default agent (`""`, else the first agent it
    /// offers) in its most recent project folder that is open on the Mac now, the same start
    /// as New Agent Chat › that folder. A terminal at the default folder when the Mac's agents
    /// aren't connected now, or it has no such folder. Only the default: New Agent Chat › any
    /// folder, the home folder too, starts there (T45: the phone refuses no folder).
    public func tapStart(on macID: String) -> NewWorkspaceTap {
        let options = options(on: macID)
        let terminal = NewWorkspaceTap(start: .terminal, directory: nil)
        guard let harness = options.agents.contains("") ? "" : options.agents.first else { return terminal }
        // The folders used from this phone first, then the Mac's by activity; only one open on the
        // Mac now counts, so a closed recent folder never hides an open one.
        let used = recents.load(macID: macID)
        let seen = seenDirectories(on: macID, limit: RecentDirectories.limit + used.count)
        let open = Set(seen)
        guard options.directories,
              let folder = (used + seen).first(where: { open.contains($0) && Self.isProjectFolder($0) }) else {
            return terminal
        }
        return NewWorkspaceTap(start: .agent(harness), directory: folder)
    }

    /// Whether `path` is a project folder, not the home folder or above it (`~`, `/`,
    /// `/Users/<name>`, `/var/root`): what a default start (a plain tap, a new task) picks first.
    /// Never a refusal; a chat the person starts in the home folder gets the Mac's own question.
    nonisolated public static func isProjectFolder(_ path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "/").map(String.init)
        if parts.isEmpty || parts == ["~"] { return false }
        if trimmed.hasPrefix("/") {
            if parts == ["var"] || parts == ["var", "root"] { return false }
            if parts.first == "Users", parts.count <= 2, parts.last != "Shared" { return false }
        }
        return true
    }

    /// The directory a plain tap uses: the last one used on that Mac, else
    /// its home. Nil when the Mac picks (the backend cannot choose).
    public func defaultDirectory(on macID: String) -> String? {
        let options = options(on: macID)
        guard options.directories, options.tapUsesLastDirectory else { return nil }
        return recents.load(macID: macID).first ?? "~"
    }

    /// Starts creating a workspace and returns its optimistic placeholder,
    /// already in the list, to push. Nil when no Mac can take it or the
    /// start is not supported there.
    @discardableResult
    public func create(start: NewWorkspaceStart = .terminal, directory: String? = nil, macID: String? = nil,
                       placement: NewWorkspacePlacement? = nil) -> Workspace? {
        guard let mac = macID.flatMap({ id in availableMacs.first { $0.id == id } }) ?? targetMac else { return nil }
        let options = options(on: mac.id)
        switch start {
        case .terminal: break
        case .agent(let harness): guard options.agents.contains(harness) else { return nil }
        case .browser: guard options.browser else { return nil }
        }
        let dir = options.directories ? (directory ?? defaultDirectory(on: mac.id)) : nil
        let request = NewWorkspaceRequest(macID: mac.id, directory: dir, start: start, placement: placement)
        let placeholder = Self.placeholder(for: request, existing: store.workspaces.filter { $0.macID == mac.id }.map(\.title))
        begin(request, placeholder: placeholder, focus: true)
        return placeholder
    }

    /// Inserts the optimistic row and starts its creation. `focus`: the row opens when pushed.
    func begin(_ request: NewWorkspaceRequest, placeholder: Workspace, focus: Bool) {
        store.insertPending(placeholder)
        if focus { store.requestFocusOnOpen(placeholder.id) }
        phases[placeholder.id] = .pending
        if let dir = request.directory { recents.note(dir, macID: request.macID) }
        tasks[placeholder.id] = Task { [weak self] in
            await self?.run(request, placeholder: placeholder)
        }
    }

    /// Whether a workspace can be renamed or closed from this phone now:
    /// its Mac is online, the backend supports it, and it is not still
    /// being created.
    public func canManage(_ workspace: Workspace) -> Bool {
        guard !store.isPending(workspace.id),
              let mac = store.activeTeam?.macs.first(where: { $0.id == workspace.macID }), mac.isOnline else { return false }
        return backend.canManage(on: mac.id)
    }

    /// Renames at once; the old title comes back if the Mac refuses.
    public func rename(_ workspace: Workspace, to title: String) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title != workspace.title, canManage(workspace),
              let old = store.renameWorkspace(workspace.id, to: title) else { return }
        track(workspace.id) { [weak self] in
            do {
                try await self?.backend.rename(workspace, to: title)
            } catch {
                self?.store.renameWorkspace(workspace.id, to: old)
                self?.onManageFailure?(workspace, ManageFailureText.rename(old), Self.message(error))
            }
        }
    }

    /// Closes at once; the row comes back if the Mac refuses.
    public func close(_ workspace: Workspace) {
        guard canManage(workspace), let removed = store.removeWorkspace(workspace.id) else { return }
        track(workspace.id) { [weak self] in
            do {
                try await self?.backend.close(workspace)
            } catch {
                self?.store.restoreWorkspace(removed.workspace, at: removed.index)
                self?.onManageFailure?(workspace, ManageFailureText.close(workspace.title), Self.message(error))
            }
        }
    }

    /// The Mac's title for Duplicate Workspace (`action.workspace.duplicate`).
    public static var duplicateTitle: String { String(localized: "mobile.workspaces.menu.duplicate", defaultValue: "Duplicate Workspace", bundle: .module) }
    /// The Mac's `action.workspace.duplicateTerminalsOnly`.
    public static var duplicateTerminalsOnlyTitle: String { String(localized: "mobile.workspaces.menu.duplicateTerminalsOnly", defaultValue: "Duplicate Workspace Without Browser Tabs", bundle: .module) }

    /// Duplicate Workspace: the Mac makes the copy; the list shows it when the Mac lists it.
    /// `browsers` false is Duplicate Workspace Without Browser Tabs. Home has no duplicate
    /// (the Mac's Home is one workspace).
    public func duplicate(_ workspace: Workspace, browsers: Bool = true) {
        guard canDuplicate(workspace) else { return }
        track(workspace.id) { [weak self] in
            do {
                _ = try await self?.backend.duplicate(workspace, browsers: browsers)
            } catch {
                self?.onManageFailure?(workspace, ManageFailureText.duplicate(workspace.title), Self.message(error))
            }
        }
    }

    public func canDuplicate(_ workspace: Workspace) -> Bool { canManage(workspace) && !workspace.isHome }

    /// What this phone may do with a Mac's workspaces now, worked out once
    /// per Mac: a list asks it for every row (`canManage` looked the Mac up
    /// in the team for each one). A pending workspace is never managed.
    public struct MacRights: Equatable, Sendable {
        public var manage: Bool
        public var arrange: Bool
        public var group: Bool

        /// Nothing: an offline Mac, or one this backend cannot manage.
        public static let none = MacRights(manage: false, arrange: false, group: false)
    }

    public func rights(onMac macID: String) -> MacRights {
        guard let mac = store.activeTeam?.macs.first(where: { $0.id == macID }), mac.isOnline, backend.canManage(on: macID) else {
            return .none
        }
        let arrange = arranger?.canArrange(on: macID) ?? false
        return MacRights(manage: true, arrange: arrange, group: arrange && grouper != nil)
    }

    @discardableResult
    func track(_ id: String, _ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let key = "manage-\(id)-\(UUID().uuidString)"
        let task = Task { [weak self] in
            await work()
            self?.tasks[key] = nil
        }
        tasks[key] = task
        return task
    }

    static func message(_ error: any Error) -> String {
        UserFacingError.message(error)
    }

    /// Waits for every creation in flight (tests and demos).
    public func settle() async {
        while let (id, task) = tasks.first {
            await task.value
            tasks[id] = nil
        }
    }

    /// A New Task whose draft couldn't leave the drafts list on disk: never started, since a draft
    /// still there after a relaunch would start it a second time.
    static var draftsNotUpdated: String {
        String(localized: "mobile.workspaceCreation.task.draftsNotUpdated",
               defaultValue: "Couldn't update this iPhone's saved drafts, so the task wasn't started.", bundle: .module)
    }

    private func run(_ request: NewWorkspaceRequest, placeholder: Workspace) async {
        defer { tasks[placeholder.id] = nil }
        do {
            if request.task != nil {
                // Off the drafts list on disk before anything reaches the Mac: a draft still
                // there after a relaunch would start the task a second time.
                await taskDrafts.flush()
                if taskDrafts.lastWriteFailed { throw WorkspaceCreationError(Self.draftsNotUpdated, isForPerson: true) }
            }
            let real = try await askingTrust(parking: placeholder.id) { try await self.backend.create(request, placeholder: placeholder) }
            store.resolvePending(placeholder.id, with: real)
            if let tab = Self.openingTab(of: real, for: request.start) {
                if request.start == .browser, let first = Self.openingTab(of: placeholder, for: request.start), first.id != tab.id {
                    onTabResolved?(first.id, tab.id)
                }
                store.requestOpen(tabID: tab.id, in: real.id)
            }
            phases[placeholder.id] = .created(real.id)
            taskOrigins[placeholder.id] = nil
            // The workspace stands from here: a task that doesn't reach its chat is reported,
            // never handed back as a draft (that would start a second agent on it).
            // A terminal launch typed its command when the workspace was made: nothing to send.
            if let task = request.task, task.launch == .chat { deliver(task, to: real) }
            if let placement = request.placement { await place(real, placement) }
        } catch {
            let message = UserFacingError.message(error)
            store.removePending(placeholder.id)
            phases[placeholder.id] = .failed(message)
            // The Mac's own words, as the person's reason: written for them, said as is; else
            // quoted as the Mac's ("Authentication required" from the agent's start).
            let refusal = error as? WorkspaceCreationError
            failures[placeholder.id] = (request, placeholder, refusal, message)
            if refusal?.mayHaveStarted == true {
                // The agent may be running it: never handed back (a second Start runs it twice).
                taskOrigins[placeholder.id] = nil
                refusedTasks[placeholder.id] = .mayHaveStarted
            } else {
                restoreTaskDraft(after: placeholder.id, reason: refusal?.isForPerson == true ? message : "The Mac said: \(message)")
            }
            // A task kept on the drafts list while a trust answer was awaited: given back above,
            // it stays where that put it; else its copy goes.
            unparkTask(placeholder.id, kept: wasRefusedTask(placeholder.id))
            onFailure?(placeholder, message)
        }
    }

    /// What the person reads for `placeholderID`'s failed creation on the Mac named `macName`,
    /// and whether Retry is offered; nil when it didn't fail (or was retried since).
    public func failureNotice(_ placeholderID: String, macName: String) -> WorkspaceCreationNotice? {
        guard let failure = failures[placeholderID] else { return nil }
        var notice = WorkspaceCreationNotice.make(mac: macName, message: failure.message, error: failure.error,
                                                  taskPlace: refusedTasks[placeholderID])
        // A New Task is handed back to its composer or drafts, never started again from here.
        if failure.request.task != nil { notice.offersRetry = false }
        return notice
    }

    /// Retry of a failed creation that offers it: the same request under the same placeholder,
    /// so a keyed create reaches the Mac with the keys of the first try and the Mac answers with
    /// the workspace that one made, if it made one. Returns the placeholder, back in the list, to
    /// push; nil when there is nothing to retry or its Mac can't take it now.
    @discardableResult
    public func retry(_ placeholderID: String) -> Workspace? {
        guard let failure = failures[placeholderID], failure.request.task == nil,
              failure.error?.retrySafe == true,
              availableMacs.contains(where: { $0.id == failure.request.macID }) else { return nil }
        failures[placeholderID] = nil
        begin(failure.request, placeholder: failure.placeholder, focus: true)
        return failure.placeholder
    }

    /// The tab the new workspace opens on: the first one of the requested kind.
    static func openingTab(of workspace: Workspace, for start: NewWorkspaceStart) -> WorkspaceTab? {
        let match: (WorkspaceTab) -> Bool = switch start {
        case .terminal: { $0.kind == .terminal }
        case .agent(let harness): { $0.kind == .agent && $0.harness == harness }
        case .browser: { $0.kind == .browser }
        }
        return workspace.tabs.first(where: match) ?? workspace.tabs.first
    }

    /// The optimistic workspace: titled after its directory (or "New
    /// Workspace"), unique on its Mac, with the requested first tab.
    public static func placeholder(for request: NewWorkspaceRequest, existing titles: [String], now: Date = Date()) -> Workspace {
        let id = "new-\(UUID().uuidString.prefix(8).lowercased())"
        let directory = request.directory ?? "~"
        let base = Self.title(for: request.directory)
        let tabID = "\(id)-t1"
        let tab = switch request.start {
        case .terminal: WorkspaceTab(id: tabID, kind: .terminal, title: "zsh", subtitle: directory)
        case .agent(let harness):
            WorkspaceTab(id: tabID, kind: .agent, title: harness.isEmpty ? "Agent Chat" : harness == "codex" ? "Codex" : harness == "claude" ? "Claude" : harness.capitalized,
                         subtitle: "New session", harness: harness)
        case .browser: WorkspaceTab(id: tabID, kind: .browser, title: "New Tab")
        }
        return Workspace(id: id, macID: request.macID, title: uniqueTitle(base, existing: titles), directory: directory,
                         tabs: [tab], lastActivityAt: now)
    }

    static func title(for directory: String?) -> String {
        guard let directory, directory != "~", directory != "/" else { return "New Workspace" }
        let last = (directory as NSString).lastPathComponent
        return last.isEmpty || last == "~" ? "New Workspace" : last
    }

    /// "cmux", then "cmux 2", "cmux 3", …
    public static func uniqueTitle(_ base: String, existing: [String]) -> String {
        let taken = Set(existing)
        guard taken.contains(base) else { return base }
        var n = 2
        while taken.contains("\(base) \(n)") { n += 1 }
        return "\(base) \(n)"
    }
}

/// No Mac is linked: nothing can be created, and a request says so (never a
/// made-up workspace).
@MainActor
public final class UnavailableWorkspaceCreationBackend: WorkspaceCreationBackend {
    public init() {}

    public func canCreate(on macID: String) -> Bool { false }

    public func options(on macID: String) -> WorkspaceCreationOptions { WorkspaceCreationOptions() }

    public func create(_ request: NewWorkspaceRequest, placeholder: Workspace) async throws -> Workspace {
        throw WorkspaceCreationError("Not connected to this Mac")
    }
}

#if DEBUG
/// Mock mode: every option, created after a short latency on an injected
/// clock. `failNext` makes the next creation fail (demo of the refusal path).
@MainActor
public final class MockWorkspaceCreationBackend: WorkspaceCreationBackend {
    public var failNext: String?
    /// The Macs' folders as the mock store lists them (MockMacFolders.swift).
    public let folderHost = MockMacFolderHost()
    /// The workspace groups each Mac lists (`WorkspaceGroupBackend.groups(on:)`), by Mac id: none
    /// unless a mock fixture sets them (`CMUX_MOBILE_MOCK_EMPTY_GROUPS=1`).
    public var listedGroups: [String: [MacWorkspaceGroup]] = [:]
    /// The refusal is the Mac's words for the person (a live chat refusal), shown as they are.
    public var failNextForPerson = false
    /// The next tab create is refused with these words (a workspace create is not).
    public var failNextTab: String?
    /// What Jump to Latest Unread and Jump to Last Prompt find (`TabAttentionBackend`).
    public var attention: (unread: TabAttentionPlace?, prompt: TabAttentionPlace?) = (nil, nil)
    /// Where Toggle Terminal and Chat's pairings and faces are kept (the shell's; none keeps nothing).
    public var keeping: (any TerminalChatKeeping)?
    private let clock: any Clock<Duration>
    private let latency: Duration

    public init(clock: any Clock<Duration> = ContinuousClock(), latency: Duration = .milliseconds(600)) {
        self.clock = clock
        self.latency = latency
    }

    public func canCreate(on macID: String) -> Bool { !links.down.contains(macID) }

    /// Macs whose link is down, as a live Mac connecting again (the `updating-workspaces-unlinked`
    /// demo): nothing is made on them. Observed, as a live link's phase is, so New Workspace follows.
    public var linkDown: Set<String> {
        get { links.down }
        set { links.down = newValue }
    }
    private let links = MockLinks()

    @Observable @MainActor final class MockLinks {
        var down: Set<String> = []
    }

    /// Agents can start from the phone (off: no agent entries, so no New Task).
    public var offersAgents = true
    /// Agent chats (acpmux, the `""` entry) can start, as a live Mac offers them, beside the named
    /// harnesses: New Workspace's New Agent Chat ▸ (its captures).
    public var offersAgentChats = false

    public func options(on macID: String) -> WorkspaceCreationOptions {
        let agents = offersAgents ? (offersAgentChats ? ["", "claude", "codex"] : ["claude", "codex"]) : []
        // A Mac that starts agent chats starts them in any of its folders (a live Mac with the app
        // tab start): Browse Folders… offers New Agent Chat there.
        return WorkspaceCreationOptions(directories: true, agents: agents, browser: true, cloneFromGit: false,
                                        agentsInAnyFolder: offersAgents && offersAgentChats)
    }

    public func create(_ request: NewWorkspaceRequest, placeholder: Workspace) async throws -> Workspace {
        try await settle()
        if case .agent(let harness) = request.start { try checkTrust(request.directory, on: request.macID, agent: harness) }
        var created = placeholder
        if let task = request.task, task.launch == .terminal {
            // What the Mac's shell would run (Mock mode records it; nothing runs).
            guard let line = task.terminalLine() else {
                throw WorkspaceCreationError("This agent can't open in a terminal from here. Open it as a chat.", isForPerson: true)
            }
            typedLines.append(line)
        } else if request.task != nil, !created.tabs.isEmpty {
            // A task's chat is a new session, as the Mac's is (mock chats named so start empty).
            created.tabs[0].subtitle = "New session"
        }
        onCreated?(created)
        return created
    }

    public func canManage(on macID: String) -> Bool { true }

    public func rename(_ workspace: Workspace, to title: String) async throws {
        try await settle()
    }

    /// The tasks sent (Mock mode only: no agent reads them). `taskFailure` fails the next one.
    public var sentTasks: [AgentTask] = []
    public var taskFailure: TaskDeliveryFailure?
    /// The command lines terminal launches typed (Mock mode only: nothing runs).
    public var typedLines: [String] = []
    /// Mock mode: the shell sends a delivered task to the workspace's mock chat.
    public var onTaskSent: (@MainActor (AgentTask, Workspace) -> Void)?
    /// Mock mode: a workspace was made (the shell rebuilds its chats, which were starting).
    public var onCreated: (@MainActor (Workspace) -> Void)?

    public func sendTask(_ task: AgentTask, in workspace: Workspace, failed: @escaping @MainActor (TaskDeliveryFailure) -> Void) throws {
        sentTasks.append(task)
        if let failure = taskFailure {
            taskFailure = nil
            failed(failure)
            return
        }
        onTaskSent?(task, workspace)
    }

    public func close(_ workspace: Workspace) async throws {
        try await settle()
    }

    /// The kinds this mock Mac opens (all of them by default).
    public var kinds: [NewTabKind] = [.agentChat, .terminal, .browser]
    /// The kinds it shows but can't open, with why (an older Mac, agents not up).
    public var unavailable: [(kind: NewTabKind, reason: String)] = []

    /// A link state that makes no tab (`CMUX_MOBILE_MOCK_LINK`, `MockStripMac`'s `link-*`
    /// actions): the Mac then offers no kind, as a live Mac without a link does. Observed, as a
    /// live link's phase is, so (+)'s menu follows it.
    public var blocked: NewTabBlock? {
        get { link.blocked }
        set { link.blocked = newValue }
    }
    private let link = MockLink()

    @Observable @MainActor final class MockLink {
        var blocked: NewTabBlock?
    }

    public func tabKinds(on macID: String) -> [NewTabKind] { blocked == nil ? kinds : [] }

    public func unavailableTabKinds(on macID: String) -> [(kind: NewTabKind, reason: String)] { blocked == nil ? unavailable : [] }

    public func newTabBlock(on macID: String) -> NewTabBlock? { blocked }

    /// What `agentCatalog` answers: the catalog, none (`empty`), a refusal (`failed`), or the
    /// catalog after `catalogDelay` (`slow`, the loading state).
    public enum CatalogMode: String, Sendable { case normal, empty, failed, slow, many }
    public var catalogMode: CatalogMode = .normal
    public var catalogDelay: Duration = .seconds(30)
    /// A real Mac's catalog to answer with (`CMUX_MOBILE_DEMO_MAC_CATALOG`); nil: ``catalogMode``'s.
    public var catalogOverride: AgentCatalog?

    public func agentCatalog(on macID: String) async throws -> AgentCatalog {
        if let catalogOverride { return catalogOverride }
        switch catalogMode {
        case .normal: break
        case .empty: return AgentCatalog(harnesses: [])
        case .failed: throw WorkspaceCreationError("Agents on this Mac aren't connected. Try again in a moment.", isForPerson: true)
        case .slow: try await clock.sleep(for: catalogDelay)
        case .many:
            // More agents than a task takes (agentLimit), and a model the account can't use.
            let sonnet = AgentModelChoice(id: "sonnet", name: "Sonnet")
            let locked = AgentModelChoice(id: "opus-max", name: "Opus Max", unavailableReason: "Not on this plan")
            return AgentCatalog(harnesses: [
                AgentHarnessChoice(id: "claude", name: "Claude Code", family: "claude", isDefault: true,
                                   models: [AgentModelChoice(id: "opus", name: "Opus"), sonnet, locked], defaultModel: "opus"),
                AgentHarnessChoice(id: "claude-cr", name: "Claude Code Router", family: "claude"),
                AgentHarnessChoice(id: "claude-work", name: "Claude Code (work)", family: "claude"),
                AgentHarnessChoice(id: "claude-review", name: "Claude Code (review)", family: "claude"),
                AgentHarnessChoice(id: "claude-docs", name: "Claude Code (docs)", family: "claude"),
                // A launcher the Mac can't run: the Mac's own reason, not a phone rule.
                AgentHarnessChoice(id: "codex", name: "Codex", family: "codex", unavailableReason: "codex isn't installed on this Mac"),
            ])
        }
        // As a Mac's acpmux lists them: each model's efforts and every mode the agent's chats
        // reported, by the Mac's names. The phone offers all of them (T45).
        let claudeEfforts = ["low", "medium", "high", "xhigh", "max"]
        let modes = [AgentSettingChoice(id: "default", name: "Manual", detail: "Always ask before making changes"),
                     AgentSettingChoice(id: "acceptEdits", name: "Accept edits", detail: "Automatically accept all file edits"),
                     AgentSettingChoice(id: "plan", name: "Plan", detail: "Create a plan before making changes"),
                     AgentSettingChoice(id: "bypassPermissions", name: "Bypass permissions", detail: "Accepts all permissions")]
        let codexModes = [AgentSettingChoice(id: "ask", name: "Ask", detail: "Asks before every command and every edit"),
                          AgentSettingChoice(id: "agent", name: "Agent", detail: "Edits and runs commands in the workspace; asks to go outside it"),
                          AgentSettingChoice(id: "agent-full-access", name: "Agent (full access)", detail: "Edits and runs anything without asking")]
        return AgentCatalog(harnesses: [
            AgentHarnessChoice(id: "claude", name: "Claude Code", family: "claude", isDefault: true,
                               models: [AgentModelChoice(id: "claude-opus-5-5", name: "Claude Opus 5.5", efforts: claudeEfforts, defaultEffort: "high",
                                                         shortName: "Opus 5.5", aliases: ["opus"]),
                                        AgentModelChoice(id: "claude-sonnet-5-5", name: "Claude Sonnet 5.5", efforts: claudeEfforts,
                                                         defaultEffort: "high", shortName: "Sonnet 5.5", aliases: ["sonnet"]),
                                        AgentModelChoice(id: "claude-haiku-5-5", name: "Claude Haiku 5.5", shortName: "Haiku 5.5", aliases: ["haiku"]),
                                        AgentModelChoice(id: "claude-opus-5", name: "Claude Opus 5", efforts: claudeEfforts, defaultEffort: "high",
                                                         shortName: "Opus 5", isCurrent: false),
                                        AgentModelChoice(id: "claude-opus-4-8", name: "Claude Opus 4.8", efforts: ["low", "medium", "high"],
                                                         defaultEffort: "high", shortName: "Opus 4.8", isCurrent: false)],
                               defaultModel: "opus", reportedModes: modes),
            AgentHarnessChoice(id: "claude-cr", name: "Claude Code Router", family: "claude",
                               models: [AgentModelChoice(id: "gpt-5.5", name: "GPT-5.5", efforts: ["low", "medium", "high"], defaultEffort: "medium"),
                                        AgentModelChoice(id: "kimi-k2", name: "Kimi K2")],
                               defaultModel: "gpt-5.5", reportedModes: modes),
            AgentHarnessChoice(id: "codex", name: "Codex", family: "codex",
                               models: [AgentModelChoice(id: "gpt-6-astra", name: "GPT-6 Astra", efforts: ["low", "medium", "high"], defaultEffort: "medium")],
                               defaultModel: "gpt-6-astra", reportedModes: codexModes),
        ])
    }

    /// Mock mode only: the tab exists in the mock store alone.
    public func createTab(_ kind: NewTabKind, in workspace: Workspace) async throws -> WorkspaceTab {
        if blocked != nil { throw WorkspaceCreationError("Not connected to this Mac") }
        try await settle()
        if case .agent(let start) = kind { try checkTrust(workspace.directory, on: workspace.macID, agent: start.harness) }
        if let message = failNextTab {
            failNextTab = nil
            throw WorkspaceCreationError(message, isForPerson: true)
        }
        let id = "t-\(UUID().uuidString.prefix(8).lowercased())"
        return switch kind {
        case .agent(let start):
            WorkspaceTab(id: id, kind: .agent, title: start.harness == "codex" ? "Codex" : "Claude", subtitle: "New session",
                         harness: start.harness ?? "claude")
        case .browser: WorkspaceTab(id: id, kind: .browser, title: "New Tab")
        case .terminal: WorkspaceTab(id: id, kind: .terminal, title: "zsh", subtitle: workspace.directory)
        }
    }

    public func closeTab(_ tab: WorkspaceTab, in workspace: Workspace) async throws {
        try await settle()
    }

    public func canEditTabs(on macID: String) -> Bool { true }

    public func renameTab(_ tab: WorkspaceTab, in workspace: Workspace, to title: String) async throws {
        try await settle()
    }

    public func duplicateTab(_ tab: WorkspaceTab, in workspace: Workspace) async throws -> WorkspaceTab {
        try await settle()
        return WorkspaceTab(id: "t-\(UUID().uuidString.prefix(8).lowercased())", kind: tab.kind, title: tab.title,
                     subtitle: tab.subtitle, harness: tab.harness, url: tab.url)
    }

    /// New tabs asked for beside a tab, with their position, and tabs whose name was cleared (tests).
    public private(set) var newTabs: [(besides: String, position: NewTabPosition)] = []
    public private(set) var clearedNames: [String] = []

    public func newTab(besides tab: WorkspaceTab, at position: NewTabPosition, in workspace: Workspace) async throws -> WorkspaceTab {
        try await settle()
        if tab.kind == .agent { try checkTrust(workspace.directory, on: workspace.macID, agent: tab.harness) }
        newTabs.append((tab.id, position))
        let id = "t-\(UUID().uuidString.prefix(8).lowercased())"
        return switch tab.kind {
        case .browser: WorkspaceTab(id: id, kind: .browser, title: "New Tab")
        case .agent: WorkspaceTab(id: id, kind: .agent, title: "Claude", subtitle: "New session", harness: tab.harness ?? "claude")
        case .terminal, .simulator: WorkspaceTab(id: id, kind: .terminal, title: "zsh", subtitle: workspace.directory)
        }
    }

    public func clearTabName(_ tab: WorkspaceTab, in workspace: Workspace) async throws {
        try await settle()
        clearedNames.append(tab.id)
    }

    public func openBrowserTab(_ url: URL, besides tab: WorkspaceTab, in workspace: Workspace) async throws -> WorkspaceTab {
        try await settle()
        return WorkspaceTab(id: "t-\(UUID().uuidString.prefix(8).lowercased())", kind: .browser, title: url.host() ?? "New Tab", url: url)
    }

    /// Links a terminal opened in a browser tab, in order (tests).
    public private(set) var openedLinks: [URL] = []

    public func openLink(_ url: URL, besides tab: WorkspaceTab, in workspace: Workspace) async throws -> WorkspaceTab {
        try await settle()
        openedLinks.append(url)
        return WorkspaceTab(id: "t-\(UUID().uuidString.prefix(8).lowercased())", kind: .browser, title: url.host() ?? url.absoluteString, url: url)
    }

    public func moveTab(_ tab: WorkspaceTab, to target: WorkspaceTab, in workspace: Workspace) async throws {
        try await settle()
    }

    /// Mock mode: the store moves the tab; a new workspace is the caller's to add.
    public func moveTab(_ tab: WorkspaceTab, from workspace: Workspace, toWorkspace destination: Workspace?) async throws -> Workspace? {
        try await settle()
        return destination
    }

    public func setTabPinned(_ tab: WorkspaceTab, in workspace: Workspace, pinned: Bool) async throws {
        try await settle()
    }

    /// Tabs Restart Shell Here was sent for, in order (tests).
    public private(set) var restartedShells: [String] = []
    /// Mock mode: the Mac started a tab's shell again (a demo sends its tree with the shell running).
    public var onRestartShell: (@MainActor (WorkspaceTab, Workspace) -> Void)?

    public func restartShell(_ tab: WorkspaceTab, in workspace: Workspace) async throws {
        try await settle()
        restartedShells.append(tab.id)
        onRestartShell?(tab, workspace)
    }

    /// Every edit the mock received, in order (tests).
    public private(set) var groupEdits: [TabGroupEdit] = []

    /// Workspaces duplicated, by id (tests), and those duplicated without browser tabs.
    public private(set) var duplicated: [String] = []
    public private(set) var duplicatedWithoutBrowsers: [String] = []

    public func duplicate(_ workspace: Workspace, browsers: Bool) async throws -> Workspace {
        try await settle()
        duplicated.append(workspace.id)
        if !browsers { duplicatedWithoutBrowsers.append(workspace.id) }
        return workspace
    }

    /// The Mac's saved tab groups (Pin Group), for Reopen / Delete Saved Tab Group….
    public var savedGroups: [SavedTabGroup] = []
    /// Saved ids reopened, and the tab each was reopened beside (tests).
    public private(set) var reopenedGroups: [(saved: String, besides: String)] = []

    public func savedTabGroups(on macID: String) async throws -> [SavedTabGroup] {
        try await settle()
        return savedGroups
    }

    public func reopenSavedTabGroup(_ saved: SavedTabGroup, besides tab: WorkspaceTab, in workspace: Workspace) async throws {
        try await settle()
        guard let index = savedGroups.firstIndex(where: { $0.id == saved.id }) else {
            throw WorkspaceCreationError(SavedTabGroupAction.gone, isForPerson: true)
        }
        reopenedGroups.append((saved.id, tab.id))
        savedGroups[index].isOpen = true
    }

    public func deleteSavedTabGroup(_ saved: SavedTabGroup, on macID: String) async throws {
        try await settle()
        savedGroups.removeAll { $0.id == saved.id }
    }

    public func editTabGroup(_ edit: TabGroupEdit, tab: WorkspaceTab, in workspace: Workspace) async throws {
        try await settle()
        groupEdits.append(edit)
    }

    /// Mock mode: every group can move both ways.
    public func canMoveTabGroup(of tab: WorkspaceTab, forward: Bool, in workspace: Workspace) -> Bool { true }

    public func newTabInGroup(of tab: WorkspaceTab, in workspace: Workspace) async throws -> WorkspaceTab {
        try await settle()
        groupEdits.append(.add(group: tab.group?.id ?? ""))
        return WorkspaceTab(id: "t-\(UUID().uuidString.prefix(8).lowercased())", kind: .terminal, title: "Terminal", group: tab.group)
    }

    /// Screen changes the mock received, in order (tests): "select 2", "new", "rename 2 build", "close 2".
    public private(set) var screenEdits: [String] = []

    public func selectScreen(_ screen: MacScreen, in workspace: Workspace) async throws {
        try await settle()
        screenEdits.append("select \(screen.id)")
    }

    public func newScreen(in workspace: Workspace) async throws -> WorkspaceTab {
        try await settle()
        screenEdits.append("new")
        return WorkspaceTab(id: "t-\(UUID().uuidString.prefix(8).lowercased())", kind: .terminal, title: "Terminal")
    }

    public func renameScreen(_ screen: MacScreen, in workspace: Workspace, to name: String) async throws {
        try await settle()
        screenEdits.append("rename \(screen.id) \(name)")
    }

    public func closeScreen(_ screen: MacScreen, in workspace: Workspace) async throws {
        try await settle()
        screenEdits.append("close \(screen.id)")
    }

    /// The next fork is refused with these words, as acpmux refuses one (a Claude chat the Mac started).
    public var failNextFork: String?

    public func forkAgentChat(_ tab: WorkspaceTab, in workspace: Workspace) async throws -> WorkspaceTab {
        try await settle()
        if let message = failNextFork {
            failNextFork = nil
            throw WorkspaceCreationError(message, isForPerson: true)
        }
        return WorkspaceTab(id: "t-\(UUID().uuidString.prefix(8).lowercased())", kind: .agent, title: tab.title, subtitle: "Fork",
                            harness: tab.harness)
    }

    public private(set) var archived: [String] = []

    public func archiveAgentChat(_ tab: WorkspaceTab, in workspace: Workspace) async throws {
        try await settle()
        archived.append(tab.id)
    }

    private func settle() async throws {
        if latency > .zero { try await clock.sleep(for: latency) }
        if let message = failNext {
            failNext = nil
            throw WorkspaceCreationError(message, isForPerson: failNextForPerson)
        }
        if let kind = failNextKind {
            failNextKind = nil
            let message = switch kind {
            case .macBusy: "The Mac was busy and didn't make it."
            case .notConnected: "This iPhone isn't connected to the Mac right now."
            case .lostConnection: "The connection to the Mac dropped before it answered."
            }
            throw WorkspaceCreationError(message, isForPerson: true, kind: kind, retrySafe: true)
        }
    }

    /// The next creation fails this way, as a live Mac's keyed create does after its retries
    /// (`-cmux-mobile-lose-next-create`: the link dropped; Retry then makes it;
    /// `-cmux-mobile-busy-next-create`, `-cmux-mobile-unreachable-next-create` likewise).
    public var failNextKind: WorkspaceCreationError.Kind?

    /// The Mac's acpmux has no trust answer for any folder yet (`-cmux-mobile-mock-trust-pending`):
    /// an agent chat's start is refused for its folder's trust (`trust.pending`), as a live Mac's
    /// is, until the phone's Trust Folder records one (``FolderTrustRecording``).
    public var refusesUntrustedFolders = false
    /// Every agent start goes to the Mac's home folder (``MockMacFolderHost/home``,
    /// `-cmux-mobile-mock-trust-home`), so its trust question asks to start there first ("Start in
    /// this home folder?").
    public var startsInHomeFolder = false
    /// The folders Trust Folder was recorded for, in order (tests).
    public private(set) var trustedFolders: [String] = []
    /// Whether each of ``trustedFolders`` came with the person's choice of the home folder.
    public private(set) var trustedHomeConfirmed: [Bool] = []

    /// An agent start in `folder` on `macID`: refused for trust while ``refusesUntrustedFolders``
    /// and nobody trusted it.
    func checkTrust(_ folder: String?, on macID: String, agent: String?) throws {
        let folder = startsInHomeFolder ? MockMacFolderHost.home : folder ?? "~"
        guard refusesUntrustedFolders, !trustedFolders.contains(folder) else { return }
        let name = agent == "codex" ? "Codex" : "Claude"
        let ask = FolderTrustAsk(macID: macID, folder: folder, agent: name, marked: false, home: startsInHomeFolder)
        throw WorkspaceCreationError("\(name) isn't trusted in \(ask.folderName) yet, so it didn't start.",
                                     isForPerson: true, retrySafe: true, trustAsk: ask)
    }
}

extension MockWorkspaceCreationBackend: FolderTrustRecording {
    public func trustFolder(_ folder: String, on macID: String, homeConfirmed: Bool) async throws {
        trustedFolders.append(folder)
        trustedHomeConfirmed.append(homeConfirmed)
    }
}

/// Toggle Terminal and Chat on mock data (`CMUX_MOBILE_MOCK_TERMINAL_AGENTS=1` lists terminals
/// running Claude Code and Codex): the Mac's View Only chat opens at once, and what the phone
/// keeps goes to `keeping`, which the shell gives the file a signed-in account keeps
/// (`KeptTerminalChats`), so a relaunch reads the pairings and faces through the real code.
extension MockWorkspaceCreationBackend: TerminalChatBackend {
    public func terminalChatListings(on macID: String) -> [TerminalChatListing] { [] }
    public func openTerminalChat(harness: String, session: String, terminalTabID: String, on macID: String) async throws -> TerminalChatOpen {
        .chat("mock-view-only-\(session)")
    }
    public func keptTerminalChat(harness: String, session: String, on macID: String) -> String? {
        keeping?.keptTerminalChat(harness: harness, session: session, on: macID)
    }
    public func keepTerminalChat(_ chat: String?, harness: String, session: String, on macID: String) {
        keeping?.keepTerminalChat(chat, harness: harness, session: session, on: macID)
    }
    public func keptTerminalChatFace(tabID: String, on macID: String) -> Bool? {
        keeping?.keptTerminalChatFace(tabID: tabID, on: macID)
    }
    public func keepTerminalChatFace(_ showsChat: Bool, tabID: String, on macID: String) {
        keeping?.keepTerminalChatFace(showsChat, tabID: tabID, on: macID)
    }
    public var keptTerminalChatsLoaded: Bool { keeping?.keptTerminalChatsLoaded ?? true }
    public func loadKeptTerminalChats() async { await keeping?.loadKeptTerminalChats() }
}
#endif

/// Where the Mac's New Tab rows put the new tab in its pane.
public enum NewTabPosition: String, Hashable, Sendable, CaseIterable {
    /// New Tab of the Same Kind: where the Mac puts any new tab.
    case sameKind
    /// New Tab to the Right: right after the tab.
    case afterCurrent
    /// New Tab at Start: the first place after the pane's pinned tabs.
    case start
    /// New Tab at End: the pane's last place.
    case end

    /// The Mac's titles (`action.newTab.ofKind`, `.toRight`, `.atStart`, `.atEnd`).
    public var title: String {
        switch self {
        case .sameKind: String(localized: "mobile.newTab.sameKind", defaultValue: "New Tab of the Same Kind", bundle: .module)
        case .afterCurrent: String(localized: "mobile.newTab.toRight", defaultValue: "New Tab to the Right", bundle: .module)
        case .start: String(localized: "mobile.newTab.atStart", defaultValue: "New Tab at Start", bundle: .module)
        case .end: String(localized: "mobile.newTab.atEnd", defaultValue: "New Tab at End", bundle: .module)
        }
    }

    /// The `move-tab` insertion index that puts a tab now at `from` in a pane whose places
    /// are `pinned` (one flag per tab, in order) and `groups` (each tab's group id, nil for
    /// none; empty for no groups) at this position, beside the tab at `anchor`. Nil when it is
    /// in place already. As the Mac's `NewTabSlot`: after the anchor goes past the anchor's
    /// whole tab group and never among pinned tabs (New Tab of the Same Kind too, the Mac's
    /// default `tabs.newTabPosition`); at start is the first place after the pinned tabs. The
    /// daemon reads the index as an insertion point in the current list, one past for a
    /// forward move.
    public func moveIndex(from: Int, anchor: Int, pinned: [Bool], groups: [String?] = []) -> Int? {
        let count = pinned.count
        guard count > 1, pinned.indices.contains(from), pinned.indices.contains(anchor), anchor != from else { return nil }
        // The places without the new tab, where the final index is counted.
        let others = pinned.indices.filter { $0 != from }
        let pinnedCount = others.prefix { pinned[$0] }.count
        let final: Int
        switch self {
        case .sameKind, .afterCurrent:
            guard var at = others.firstIndex(of: anchor) else { return nil }
            if groups.indices.contains(anchor), let group = groups[anchor] {
                while at + 1 < others.count, groups.indices.contains(others[at + 1]), groups[others[at + 1]] == group { at += 1 }
            }
            final = max(at + 1, pinnedCount)
        case .start: final = pinnedCount
        case .end: final = count - 1
        }
        let clamped = min(max(final, 0), count - 1)
        guard clamped != from else { return nil }
        return clamped > from ? clamped + 1 : clamped
    }
}
