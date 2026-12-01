import CmuxNextActions
import CmuxNextDaemon

/// How a workspace that `newTab` creates takes focus.
nonisolated struct NewWorkspaceFocus: Equatable, Decodable {
    /// Selected in the active window. When false, the most recent window
    /// lists it without showing it (the CLI's default).
    var shows: Bool
    /// Its window becomes key and the app activates.
    var activatesApp: Bool

    init(shows: Bool, activatesApp: Bool) {
        self.shows = shows
        self.activatesApp = activatesApp
    }
}

/// `newTab`'s decisions (`AppActions.newWorkspace`), asked of Rust (cmux-tui/crates/cmux-app-workspace-creation,
/// `new_workspace.rs`, op `workspace_creation_new_workspace`): who asked, whether the workspace shows, where it
/// starts, which window lists it, and where the person's keys go while it is made. The window lookups, the
/// Cloud route and the create itself stay in Swift.
nonisolated struct NewWorkspaceDecision: Decodable {
    /// The person's own run (the run's own origin: a script's nested run is not the person's).
    var byPerson: Bool
    /// The spawn opens the New Tab page (only the person's own run does).
    var opensNewTabPage: Bool
    /// `focus` and `activate`: the keyboard, menu and palette pass neither and show it in the key window;
    /// only `activate: true` with focus takes the Mac's focus (`cmux open <dir>` run by a person).
    var focus: NewWorkspaceFocus
    /// It starts in the folder of the focused terminal or chat.
    var inheritsCwd: Bool
    /// The app picks a target window (shown, or no window open).
    var picksTarget: Bool
    /// Refused before anything: the named machine has no connection.
    var refusal: String?
    /// The New Tab page opens.
    var opensPage: Bool
    /// The keys from now wait for the page's field (it opens in the window they type in).
    var holdsPageKeys: Bool
    /// The keys from now go to its first terminal, in the source window.
    var holdsTerminalKeys: Bool
    /// Automation's shown create: made and listed unshown, shown once made unless a text input has the keyboard.
    var quiet: Bool

    /// The decisions for `spawn` and `facts`; with no answer, the plain create: shown unless `focus` is false,
    /// in a picked window, holding no keys.
    @MainActor init(_ spawn: WorkspaceSpawn, facts: Facts) {
        if let decision = WorkspaceCreationFFI.call("new_workspace", Request(spawn: Spawn(spawn), facts: facts), as: Self.self) {
            self = decision
            return
        }
        let shows = facts.focus ?? true
        byPerson = (facts.runOrigin ?? facts.origin) == ActionOrigin.user.rawValue
        opensNewTabPage = byPerson && spawn.opensNewTabPage
        focus = NewWorkspaceFocus(shows: shows, activatesApp: shows && facts.activate == true)
        inheritsCwd = false
        picksTarget = true
        refusal = facts.hasMachine && !facts.machineConnected ? WorkspaceVerbStrings.machineNotConnected : nil
        opensPage = false
        holdsPageKeys = false
        holdsTerminalKeys = false
        quiet = false
    }

    /// What `newTab` reads of the invocation and the app.
    nonisolated struct Facts: Encodable {
        var origin: String?
        var runOrigin: String?
        var focus: Bool?
        var activate: Bool?
        var hasMachine: Bool
        var machineConnected: Bool
        var inheritsWindowCwd: Bool
        var focusedOnHome: Bool
        var hasOpenWindow: Bool
        var sourceWindow: String?
        var targetWindow: String?
        var tabs: TabFacts
    }

    /// The agent tab facts of the daemon the workspace is born on.
    nonisolated struct TabFacts: Encodable {
        var canHostChat: Bool
        var hasLocalHost: Bool
        var holdsTabs: Bool
        var daemonIsLocal: Bool

        @MainActor init(_ tabs: AgentTabStore, on daemon: DaemonService) {
            canHostChat = tabs.canHostChat
            hasLocalHost = tabs.localHost != nil
            holdsTabs = tabs.holdsTabs(daemon)
            daemonIsLocal = daemon.isLocal
        }
    }

    /// The parts of `WorkspaceSpawn` the decisions read.
    private nonisolated struct Spawn: Encodable {
        var opensNewTabPage: Bool
        var command: String?
        var hasFirstChat: Bool
        var firstSession: String?

        @MainActor init(_ spawn: WorkspaceSpawn) {
            opensNewTabPage = spawn.opensNewTabPage
            command = spawn.command
            hasFirstChat = spawn.firstChat != nil
            firstSession = spawn.firstSession
        }
    }

    private nonisolated struct Request: Encodable {
        var spawn: Spawn
        var facts: Facts
    }
}
