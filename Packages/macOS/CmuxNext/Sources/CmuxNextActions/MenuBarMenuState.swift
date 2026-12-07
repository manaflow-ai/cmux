public import Foundation

/// What the menu bar menu shows besides its fixed rows, read each time it opens: Computer Use,
/// the Unread and Active chats, who is signed in, whether cmux keeps the Mac awake, how many
/// agents work or wait, and whether a downloaded update waits.
///
/// The App fills it from Cloud auth, the daemon store and the updater (`MenuBarExtraHost`); tests
/// build one by hand.
///
/// ```swift
/// let state = MenuBarMenuState(account: .init(lines: ["Ada", "ada@example.com"], team: "Manaflow"),
///                              agentsWorking: 3, agentsNeedingInput: 1)
/// ```
public nonisolated struct MenuBarMenuState: Sendable, Hashable {
    /// The signed-in cmux account.
    public struct Account: Sendable, Hashable {
        /// The name, then the email when it differs; the first line carries the avatar.
        public var lines: [String]
        /// The selected team's name; its row opens the team picker.
        public var team: String?
        /// The selected team's icon: a person for the person's own team, people for a shared one.
        public var teamSymbol: String

        /// - Parameters:
        ///   - lines: Who is signed in, top to bottom.
        ///   - team: The selected team, nil without one.
        ///   - teamSymbol: The team row's SF Symbol (the account menu's and Switch Active Team's).
        public init(lines: [String], team: String? = nil, teamSymbol: String = "person.2") {
            self.lines = lines
            self.team = team
            self.teamSymbol = teamSymbol
        }
    }

    /// One agent chat in the Unread or Active list (Leo, 2026-12-01: "we need to be able to
    /// actually surface the names of the chats and/or workspaces"). The app fills the chat's own
    /// fields; Rust (cmux-action-catalog `chat_rows`) words the row from them: its first line (the
    /// name and workspace, ``title`` on a row), its second (``detail``) and the full name (``name``).
    public struct Chat: Sendable, Hashable {
        /// The acpmux session id; a click opens the chat in its workspace.
        public var id: String
        /// The chat's title, as the sidebar names it; on a row, the row's first line.
        public var title: String
        /// The harness id (`claude-code`, `codex`), whose mark the row shows; nil draws the fallback.
        public var harness: String?
        /// The agent's display name ("Claude Code"), nil when the brand catalog has none.
        public var harnessName: String?
        /// The workspace the chat is in, by its sidebar name; nil when it is in none.
        public var workspace: String?
        /// The chat's folder name, what the row names when the chat has no name and no workspace.
        public var project: String?
        /// acpmux's lane state: `working`, `input`, `idle`, `failed` or `lost`.
        public var state: String?
        /// The other machine it runs on, by its sidebar name; nil on this Mac.
        public var machine: String?
        /// It runs in cmux Cloud.
        public var cloud: Bool
        /// When it last changed.
        public var at: Date?
        /// A row's second line: the agent, the state and where it runs (from Rust).
        public var detail: String?
        /// A row's full chat name, for its tooltip (from Rust).
        public var name: String?

        public init(id: String, title: String, harness: String? = nil, harnessName: String? = nil, workspace: String? = nil,
                    project: String? = nil, state: String? = nil, machine: String? = nil, cloud: Bool = false, at: Date? = nil,
                    detail: String? = nil, name: String? = nil) {
            self.id = id
            self.title = title
            self.harness = harness
            self.harnessName = harnessName
            self.workspace = workspace
            self.project = project
            self.state = state
            self.machine = machine
            self.cloud = cloud
            self.at = at
            self.detail = detail
            self.name = name
        }
    }

    /// The chats of one list, capped: the first ``MenuBarMenuSpec/chatLimit`` and how many more.
    public struct Chats: Sendable, Hashable {
        public var shown: [Chat]
        /// The chats past the cap; above 0 the list ends with More….
        public var more: Int

        public init(shown: [Chat] = [], more: Int = 0) {
            self.shown = shown
            self.more = more
        }

        /// The first `limit` of `chats` and the count of the rest. Rust sorts a list newest first
        /// before it caps it again, so a list sent whole (`limit: .max`) shows its newest.
        public init(_ chats: [Chat], limit: Int = MenuBarMenuSpec.chatLimit) {
            self.init(shown: Array(chats.prefix(limit)), more: max(0, chats.count - limit))
        }
    }

    /// Computer Use on this Mac: the agent sessions cmux Remote's worker reports (who acts, on which
    /// app), or the feature ready with none.
    public struct ComputerUse: Sendable, Hashable {
        /// The sessions that acted, newest action first; empty when no agent used an app.
        public var sessions: [Session]
        /// The newest session, nil when Computer Use is on and nothing drives an app.
        public var session: Session? { sessions.first }

        /// An agent session of the worker.
        public struct Session: Sendable, Hashable {
            public var id: String
            /// The agent's name ("Claude Code"), nil when the worker has none.
            public var agent: String?
            /// The app it drives (its name and bundle id), nil when the worker does not know it.
            public var appName: String?
            public var bundleID: String?
            /// It acted within the last 2 s.
            public var acting: Bool
            /// The person stopped its Computer Use (the menu's Stop); Resume lets it act again.
            public var stopped: Bool

            public init(id: String, agent: String? = nil, appName: String? = nil, bundleID: String? = nil, acting: Bool = false,
                        stopped: Bool = false) {
                self.id = id
                self.agent = agent
                self.appName = appName
                self.bundleID = bundleID
                self.acting = acting
                self.stopped = stopped
            }
        }

        /// The floating live preview panel (`computerUse.floatingPreview`, prototype): nil while the
        /// setting is off (no row), else whether the panel shows now (the row hides or shows it).
        public var floatingPreview: Bool?

        public init(sessions: [Session] = [], floatingPreview: Bool? = nil) {
            self.sessions = sessions
            self.floatingPreview = floatingPreview
        }

        public init(session: Session?) {
            self.init(sessions: session.map { [$0] } ?? [])
        }
    }

    /// cmux holds off idle sleep (`KeepAwakeService`): the line that says so and why.
    public struct KeepingAwake: Sendable, Hashable {
        /// Terminal commands that keep it awake (`sessions.keepAwakeForCommands`); 0 hides their line.
        public var commands: Int
        /// The setting behind the hold (`sessions.keepAwake`, `phone.keepAwake`), which the line
        /// opens; nil (the Keep Mac Awake action alone) leaves it a plain line.
        public var setting: String?

        public init(commands: Int = 0, setting: String? = nil) {
            self.commands = commands
            self.setting = setting
        }
    }

    /// Computer Use, nil when it is off or not set up: the menu then has no Computer Use row.
    public var computerUse: ComputerUse?
    /// cmux keeps the Mac awake, nil when it does not: no line.
    public var keepingAwake: KeepingAwake?
    /// The agent chats with a result nobody has read, newest first.
    public var unread: Chats
    /// The agent chats waiting on the person or running a turn (the Active list), newest first.
    public var running: Chats
    /// Nil when signed out: the menu offers Sign In instead.
    public var account: Account?
    /// This Mac's tabs whose agent runs a turn.
    public var agentsWorking: Int
    /// Tabs whose agent waits on the person (a permission, a question).
    public var agentsNeedingInput: Int
    /// A downloaded update waits: Restart to Update replaces Check for Updates.
    public var updateReady: Bool
    /// Show/Hide All Windows' system-wide key is on (`app.globalHotKey`): Open cmux shows it.
    public var showsGlobalKey: Bool
    /// What Sign In signs in to ("Signs in to cmux.com"), the line under it while signed out; nil hides it.
    public var signInBackend: String?

    /// - Parameters:
    ///   - account: The signed-in account, nil when signed out.
    ///   - agentsWorking: Agents running a turn; 0 hides the line.
    ///   - agentsNeedingInput: Agents waiting on the person; 0 hides the row.
    ///   - updateReady: A downloaded update waits for Restart to Update.
    ///   - showsGlobalKey: Open cmux shows the system-wide key.
    ///   - computerUse: Computer Use's row, nil for none.
    ///   - unread: The Unread list; empty hides the section.
    ///   - running: The Active list (waiting or running); empty hides the section.
    ///   - keepingAwake: cmux keeps the Mac awake; nil hides the line.
    ///   - signInBackend: What Sign In signs in to, shown under it while signed out; nil hides it.
    public init(account: Account? = nil, agentsWorking: Int = 0, agentsNeedingInput: Int = 0,
                updateReady: Bool = false, showsGlobalKey: Bool = false, computerUse: ComputerUse? = nil,
                unread: Chats = Chats(), running: Chats = Chats(), keepingAwake: KeepingAwake? = nil,
                signInBackend: String? = nil) {
        self.signInBackend = signInBackend
        self.computerUse = computerUse
        self.keepingAwake = keepingAwake
        self.unread = unread
        self.running = running
        self.account = account
        self.agentsWorking = agentsWorking
        self.agentsNeedingInput = agentsNeedingInput
        self.updateReady = updateReady
        self.showsGlobalKey = showsGlobalKey
    }
}

/// This Mac's numbers the compact load beside the menu bar icon shows (`app.menuBarLoad`): the
/// 1-minute load average, the cores it is judged against and the share of memory available.
/// Rust words them (``MenuBarMenuSpec/loadTitle(_:)``).
public nonisolated struct MenuBarLoadSample: Sendable, Hashable {
    public var load1: Double
    public var cores: Int
    /// 0 to 1; nil when the system does not say.
    public var availableRAM: Double?

    public init(load1: Double, cores: Int, availableRAM: Double?) {
        self.load1 = load1
        self.cores = cores
        self.availableRAM = availableRAM
    }
}
