public import CmuxNextActions
public import CmuxNextAgentPane
public import CmuxNextBridge
public import CmuxNextDaemon
public import CmuxNextDaemonService
public import CmuxNextLayout
public import CmuxNextSidebar
import Foundation

/// The sidebar surface needed by a workspace spawn callback. The app owns the
/// concrete bridge; the spawn value only depends on its read-only projection.
@MainActor
public protocol WorkspaceSpawnSidebar: AnyObject {
    var sections: [SidebarRowSection] { get }
}

/// What a new workspace's first terminal starts with. The keyboard, menu,
/// and palette pass nothing; the CLI (`cmux new-workspace`) passes a cwd,
/// name, command, and extra environment through `newTab`'s arguments.
public struct WorkspaceSpawn: Sendable {
    public var cwd: String?
    /// The new workspace's key, fixed by a caller that records the workspace before it exists (Import
    /// from Conductor, so a run cut off midway knows which workspace it half made); nil: a new key.
    public var key: WorkspaceKey?
    public var inheritedCwd: String?
    public var name: String?
    public var command: String?
    public var env: [String: String] = [:]
    public var keep = false
    public var profile: ProfileID?
    public var browserProfile: String?
    public var slot: WorkspaceSlot?
    public var placesBySetting = true
    /// False places a section create at the setting's top or bottom without inheriting the
    /// current workspace's group. The after-current setting still uses the current workspace.
    public var placesFromCurrent = true
    public var onListed: (@MainActor @Sendable (String, any WorkspaceSpawnSidebar) -> Void)?
    public var opensNewTabPage = false
    /// A person's own New Workspace that opens with a terminal, not the New Tab page (Settings > General > Work
    /// style: Terminals). It starts the close relation and opens a folded group as the New Tab page's create does.
    public var personsTerminalWorkspace = false
    public var firstChat: AgentPaneSeed?
    public var firstSession: String?
    public var inputToken: String?
    /// Work on the first terminal, inside the create (a browser workspace opens its tab, then closes
    /// the terminal; `WorkspaceHandlers.createAndShow`): a failure fails the create, which closes the
    /// workspace while it is still empty and releases its window's claim.
    public var onFirstTerminal: (@Sendable (DaemonConnection, CreateTerminalResult) async throws -> Void)?
    /// The workspace's only tab is this browser tab, made by the create itself on a daemon that serves
    /// `workspace-first-tab-v1` (one request, no terminal at any point); ``onBrowserTab`` then works on
    /// the tab. An older daemon gets the terminal and ``onFirstTerminal``.
    public var firstBrowser: WorkspaceFirstBrowserTab?
    /// The browser tabs after ``firstBrowser``, in order, each sent to the new workspace itself (no terminal hosts them).
    public var moreBrowsers: [WorkspaceFirstBrowserTab] = []
    /// Whether the tabs of ``moreBrowsers`` stay in the background (`activate: false`); nil: the daemon has no such field.
    public var moreBrowsersActivate: Bool?
    /// Work on each browser tab the create made (its index: 0 is ``firstBrowser``); a failure is the create's.
    public var onBrowserTab: (@Sendable (DaemonConnection, Int, NewFrontendBrowserTabRequest.Response) async throws -> Void)?

    public init(cwd: String? = nil, name: String? = nil, command: String? = nil, env: [String: String] = [:], keep: Bool = false,
                profile: ProfileID? = nil, newTabPage: Bool = false, key: WorkspaceKey? = nil) {
        opensNewTabPage = newTabPage
        self.key = key
        self.cwd = cwd
        self.name = name
        self.command = command
        self.env = env
        self.keep = keep
        self.profile = profile
    }

    /// Settings > General > Work style: with Terminals (`terminals`), a person's Cmd-N opens a terminal, not the New Tab
    /// page. Re-pin bridge: the pinned app FFI predates `NewWorkspaceFacts.terminal_first`, so the spawn asks for no page
    /// here too, which every version of the rule reads the same way. Delete the bridge once the FFI re-pin lands.
    public mutating func workStyle(terminals: Bool) -> Bool {
        if terminals { opensNewTabPage = false }
        return terminals
    }

    /// Takes Rust's answer (`NewWorkspaceDecision`): only the person's own run opens the New Tab page and its key hold;
    /// with Terminals, the person's own run with no command is ``personsTerminalWorkspace``.
    public mutating func settle(newTabPage: Bool, byPerson: Bool, terminals: Bool) {
        opensNewTabPage = newTabPage
        personsTerminalWorkspace = terminals && byPerson && command == nil
    }

    public init(opening directory: String?) {
        self.init(cwd: directory, name: directory.flatMap(Self.folderName))
    }

    /// `newTab`'s arguments (`cmux new-workspace`): Rust reads them (`workspace_creation_spawn_from_invocation`): the
    /// cwd with `~` expanded, the name (else the cwd's folder), the command, `keep`, the profile, the `env` JSON object's
    /// strings, and the New Tab page for a person's press with no command. No answer: a spawn with nothing of its own.
    public init(_ invocation: ActionInvocation) {
        let args = InvocationArgs(cwd: invocation["cwd"]?.stringValue, name: invocation["name"]?.stringValue,
                                  command: invocation["command"]?.stringValue, keep: invocation["keep"]?.boolValue,
                                  profileTarget: invocation["profile"]?.targetValue?.id, profile: invocation["profile"]?.stringValue,
                                  env: invocation["env"]?.stringValue, origin: invocation.origin == .user ? "user" : nil,
                                  home: NSHomeDirectory(), base: FileManager.default.currentDirectoryPath)
        guard let answer = WorkspaceCreationFFI.call("spawn_from_invocation", args, as: SpawnFacts.self) else { return }
        cwd = answer.cwd
        name = answer.name
        command = answer.command
        keep = answer.keep
        profile = answer.profile.map(ProfileID.init(rawValue:))
        env = answer.env
        opensNewTabPage = answer.opensNewTabPage
    }

    /// One read of the placement `setting` for the create of `key` into `window`: tells the close-selection `rule` of
    /// the relation the create starts (``closeRelation(setting:)``), before the window can show it, and returns
    /// ``placement(setting:)``. A second read of the setting is a second walk of the sidebar's rows.
    ///
    /// A create that starts a relation is a person's own New Workspace (the key, the +, the menu, the palette). While
    /// its row keeps the current anchor it joins that workspace's group under every setting, so `rows`, the window's
    /// sidebar, first opens the folded groups that hide that workspace
    /// (``SidebarModel/openGroups(forNewWorkspaceOn:from:)``): the new row shows. `machine` is the new workspace's;
    /// nil (its daemon is not connected: the create fails) opens nothing. Every other create (the command line, an
    /// agent, a script, a move, a duplicate) starts no relation and leaves a folded group folded.
    @MainActor
    public func placement(setting: NewWorkspaceDefaultSlot, opening key: String, in window: String?, tells rule: WindowCloseSelection,
                          on machine: CmuxNextSidebar.MachineID? = nil,
                          rows: SidebarModel? = nil) -> (row: NewWorkspaceDefaultSlot?, rule: NewWorkspaceDefaultSlot?) {
        let relation = closeRelation(setting: setting)
        if let window { rule.expect(key, in: window, relation: relation) }
        let placed = placement(setting: setting)
        if window != nil, relation != .none, let machine, let current = placed.row?.current {
            rows?.openGroups(forNewWorkspaceOn: machine, from: SidebarWorkspaceID(current))
        }
        return placed
    }

    /// The close-selection relation this create into a window starts (plans/cmux-next/close-focus.md, "One
    /// close-selection rule"). Rust decides (`WindowCloseSelection.relation`) from the facts given here: the
    /// create opens the New Tab page (a duplicate, a template, a move, a session transfer, an import and a
    /// command workspace never do; a person's Cmd-N with Terminals counts as it), its run is the person's and may
    /// change the view, and the `setting` puts the new row after the current one. Only a person's own New Workspace
    /// gets one: `.task` after the current row (it lasts as a link tab's relation does), `.quick` at the top or the
    /// end (the quick look-up).
    public func closeRelation(setting: NewWorkspaceDefaultSlot) -> WindowCloseSelection.Relation {
        WindowCloseSelection.relation(opensNewTabPage: opensNewTabPage || personsTerminalWorkspace,
                                      personsAction: ActionRunScope.isPersonsAction(),
                                      mayChangeView: ActionRunScope.viewChangeAllowed(), afterCurrent: setting.placesAfterCurrent)
    }

    /// A plain Cmd-N: the New Tab page with nothing of its own (no key, chat, session, command, browser profile or
    /// folder), which may show the workspace reserved before the key (``DaemonStore/reservedWorkspaceUse(plain:home:)``).
    /// Rust decides (`workspace_creation_spawn_facts`); no answer: not plain.
    public var isPlainNewTabPage: Bool { facts(local: true)?.plainNewTabPage ?? false }

    /// The folder the workspace starts in: its own, else (on this Mac) its room's default and then the folder it
    /// inherited, else the daemon's default (`workspace_creation_start_folder`); no answer: its own.
    public func startFolder(roomFolder: String?, local: Bool, daemonDefault: String?) -> String? {
        let request = StartFolderRequest(spawn: SpawnFacts(self), roomFolder: roomFolder, local: local,
                                         daemonDefault: daemonDefault, home: NSHomeDirectory())
        guard let answer = WorkspaceCreationFFI.call("start_folder", request, as: CwdReply.self) else { return cwd }
        return answer.cwd
    }

    /// The first terminal's environment: `app` (this Mac's launch identity; empty on a Cloud machine), then the room's
    /// `room`, then the caller's ``env``, then the placement keys hooks read (`CMUX_WORKSPACE_ID`, `CMUX_SURFACE_ID`);
    /// a later one wins (`workspace_creation_terminal_env`). No answer: the caller's keys.
    public func terminalEnvironment(app: [String: String], room: [String: String]?, workspace: WorkspaceKey, terminal: TerminalID) -> [String: String] {
        let request = TerminalEnvRequest(app: app, room: room, caller: env, workspace: workspace.rawValue, terminal: terminal.rawValue)
        return WorkspaceCreationFFI.call("terminal_env", request, as: EnvReply.self)?.env ?? env
    }

    /// The name this create's row shows from the press: its own, else (only for a create into a window, which shows a
    /// row) the daemon's next default name `next()`; nil keeps the daemon's own numbering.
    public func rowName(inWindow: Bool, next: () -> String) -> String? {
        name ?? (inWindow ? next() : nil)
    }

    /// Whether the store can show this create's workspace before the daemon answers (`WorkspaceSpawner.shown`): the New
    /// Tab page, a chat or a session, with no command and no browser profile, and a folder of its own only on this Mac.
    /// Rust decides (`workspace_creation_spawn_facts`); no answer: it waits for the daemon.
    public func showsBeforeDaemon(local: Bool) -> Bool { facts(local: local)?.showsBeforeDaemon ?? false }

    /// The default slot of this create's sidebar row and the rule it is placed by, from the window's
    /// `workspaces.newPlacement` rule `setting`: a create that does not place itself from the window's current
    /// workspace loses that anchor (except `afterCurrent`), and only a create placed by the setting gets a rule. A
    /// create with a slot of its own shows its row there (no default row) and keeps the rule only as the fallback for
    /// a slot whose anchor closed during the create: never the daemon's place, which can be the sidebar's end (Leo
    /// 2026-11-06). Rust decides (`workspace_creation_spawn_placement`) which slots there are and whether each keeps
    /// the current anchor; the rest of `setting` (its machine, its gaps) stays as it is. No answer: neither (the
    /// daemon's place).
    @MainActor
    public func placement(setting: NewWorkspaceDefaultSlot) -> (row: NewWorkspaceDefaultSlot?, rule: NewWorkspaceDefaultSlot?) {
        let request = SpawnPlacementRequest(
            setting: DefaultSlotFacts(placement: setting.placement.rawValue, current: setting.current,
                                      currentMachine: setting.currentMachine, named: setting.named),
            placing: SpawnPlacing(hasSlot: slot != nil, placesBySetting: placesBySetting, placesFromCurrent: placesFromCurrent))
        guard let answer = WorkspaceCreationFFI.call("spawn_placement", request, as: SpawnPlacementReply.self) else { return (nil, nil) }
        func kept(_ answered: AnchorReply?) -> NewWorkspaceDefaultSlot? {
            guard let answered else { return nil }
            var rule = setting
            rule.current = answered.current
            return rule
        }
        return (kept(answer.row), kept(answer.rule))
    }

    /// What a new workspace's first terminal starts with (``TerminalStart``). On this Mac (`local`) it gets the app's
    /// environment `app` and the room's defaults `room`; on another machine only the caller's keys and that machine's
    /// default folder. The environment goes only to a daemon that takes one (`sendsEnv`), and `keep` only to one that
    /// reaps terminals (`reaps`). Rust decides (`workspace_creation_terminal_start`); no answer: its own folder only.
    public func terminalStart(app: [String: String], room: ProfileDefaults?, local: Bool, daemonDefault: String?,
                              workspace: WorkspaceKey, terminal: TerminalID, sendsEnv: Bool, reaps: Bool) -> TerminalStart {
        let request = TerminalStartRequest(spawn: SpawnFacts(self), facts: TerminalStartFacts(
            app: app, room: room, local: local, daemonDefault: daemonDefault, workspace: workspace.rawValue,
            terminal: terminal.rawValue, sendsEnv: sendsEnv, reaps: reaps, home: NSHomeDirectory()))
        guard let answer = WorkspaceCreationFFI.call("terminal_start", request, as: TerminalStartReply.self) else {
            return TerminalStart(env: nil, keep: nil, cwd: cwd)
        }
        return TerminalStart(env: answer.env, keep: answer.keep, cwd: answer.cwd)
    }

    /// The folder's name a workspace opened on `directory` shows (`workspace_creation_folder_name`: its last
    /// component, standardized against this process's folder); nil for none (`/`, empty) or no answer.
    public static func folderName(_ directory: String) -> String? {
        let request = FolderNameRequest(directory: directory, base: FileManager.default.currentDirectoryPath)
        return WorkspaceCreationFFI.call("folder_name", request, as: NameReply.self)?.name
    }

    private func facts(local: Bool) -> SpawnFactsReply? {
        WorkspaceCreationFFI.call("spawn_facts", SpawnFactsRequest(spawn: SpawnFacts(self), local: local, tabs: AgentTabFacts()),
                                  as: SpawnFactsReply.self)
    }
}

/// A spawn as the `workspace_creation_*` ops read it (the crate's `Spawn`): its values, and only whether each closure
/// or app object (a slot, a first chat, a first browser) is there.
private struct SpawnFacts: Codable {
    var cwd: String?
    var key: String?
    var inheritedCwd: String?
    var name: String?
    var command: String?
    var env: [String: String] = [:]
    var keep = false
    var profile: String?
    var browserProfile: String?
    var hasSlot = false
    var opensNewTabPage = false
    var hasFirstChat = false
    var firstSession: String?
    var inputToken: String?
    var hasFirstBrowser = false

    init(_ spawn: WorkspaceSpawn) {
        cwd = spawn.cwd
        key = spawn.key?.rawValue
        inheritedCwd = spawn.inheritedCwd
        name = spawn.name
        command = spawn.command
        env = spawn.env
        keep = spawn.keep
        profile = spawn.profile?.rawValue
        browserProfile = spawn.browserProfile
        hasSlot = spawn.slot != nil
        opensNewTabPage = spawn.opensNewTabPage
        hasFirstChat = spawn.firstChat != nil
        firstSession = spawn.firstSession
        inputToken = spawn.inputToken
        hasFirstBrowser = spawn.firstBrowser != nil
    }
}

private struct InvocationArgs: Encodable {
    var cwd: String?
    var name: String?
    var command: String?
    var keep: Bool?
    var profileTarget: String?
    var profile: String?
    var env: String?
    var origin: String?
    var home: String
    var base: String?
}

private struct AgentTabFacts: Encodable {
    var canHostChat = false
    var hasLocalHost = false
    var holdsTabs = false
    var daemonIsLocal = false
}

private struct SpawnFactsRequest: Encodable {
    var spawn: SpawnFacts
    var local: Bool
    var tabs: AgentTabFacts
}

private struct SpawnFactsReply: Decodable {
    var plainNewTabPage: Bool
    var showsBeforeDaemon: Bool
}

private struct StartFolderRequest: Encodable {
    var spawn: SpawnFacts
    var roomFolder: String?
    var local: Bool
    var daemonDefault: String?
    var home: String
}

private struct CwdReply: Decodable {
    var cwd: String?
}

private struct TerminalEnvRequest: Encodable {
    var app: [String: String]
    var room: [String: String]?
    var caller: [String: String]
    var workspace: String
    var terminal: String
}

private struct EnvReply: Decodable {
    var env: [String: String]
}

private struct DefaultSlotFacts: Encodable {
    var placement: String
    var current: String?
    var currentMachine: String?
    var named: Bool
}

private struct SpawnPlacing: Encodable {
    var hasSlot: Bool
    var placesBySetting: Bool
    var placesFromCurrent: Bool
}

private struct SpawnPlacementRequest: Encodable {
    var setting: DefaultSlotFacts
    var placing: SpawnPlacing
}

/// A slot of the answer: only whether it keeps the current anchor.
private struct AnchorReply: Decodable {
    var current: String?
}

private struct SpawnPlacementReply: Decodable {
    var row: AnchorReply?
    var rule: AnchorReply?
}

private struct TerminalStartFacts: Encodable {
    var app: [String: String]
    var room: ProfileDefaults?
    var local: Bool
    var daemonDefault: String?
    var workspace: String
    var terminal: String
    var sendsEnv: Bool
    var reaps: Bool
    var home: String
}

private struct TerminalStartRequest: Encodable {
    var spawn: SpawnFacts
    var facts: TerminalStartFacts
}

private struct TerminalStartReply: Decodable {
    var env: [String: String]?
    var keep: Bool?
    var cwd: String?
}

private struct FolderNameRequest: Encodable {
    var directory: String
    var base: String?
}

private struct NameReply: Decodable {
    var name: String?
}

/// What a new workspace's first terminal starts with (``WorkspaceSpawn/terminalStart(app:room:local:daemonDefault:workspace:terminal:sendsEnv:reaps:)``).
public struct TerminalStart: Sendable, Equatable {
    /// Its environment; nil for a daemon that takes none.
    public var env: [String: String]?
    /// True keeps it after its program exits; nil leaves the daemon's default.
    public var keep: Bool?
    /// The folder it starts in.
    public var cwd: String?

    public init(env: [String: String]?, keep: Bool?, cwd: String?) {
        self.env = env
        self.keep = keep
        self.cwd = cwd
    }
}

extension WorkspaceSpawn {
    /// Terminal-First (Work Style: Terminals, `on`): a workspace that would open on the New Tab page opens a terminal.
    /// `WindowManager.startWorkspace` applies it to every create (Cmd-N, New Window, New Space, a space switched to with
    /// nothing in it, the Dock's and a reopen's window, the launch's first workspace), so no entry point brings the page
    /// back. An asked-for chat (`firstChat`, `firstSession`: a chat link, Open in New Workspace) is the person's pick and stays.
    public func terminalFirst(_ on: Bool) -> WorkspaceSpawn {
        guard on, opensNewTabPage else { return self }
        var spawn = self
        spawn.opensNewTabPage = false
        return spawn
    }
}
