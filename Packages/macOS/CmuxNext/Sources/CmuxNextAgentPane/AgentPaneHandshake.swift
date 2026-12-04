public import CmuxNextSettings
public import Foundation

/// The versioned host handshake: the one value Swift hands the React agent
/// pane (`webviews/src/agent-session/acpmux`). Everything above it, the
/// acpmux WebSocket protocol, session state and rendering, is TypeScript.
///
/// The page asks for it with `ready` over the `agentSession` message handler.
/// The page never gets the daemon's endpoint or either token: the host owns
/// the socket (``AgentPaneTransport``) and the page talks to it through the
/// bridge (`transport.open`, `transport.send`, `transport.close`). Field names
/// match the TypeScript `AcpmuxHostConfig`; bump ``currentVersion`` for any
/// change a page of the old version would misread.
public nonisolated struct AgentPaneHandshake: Codable, Sendable, Equatable {
    /// 2: the socket moved to the host (`acpmux-bridge`); no endpoint or token.
    public static let currentVersion = 2

    public nonisolated enum Transport: String, Codable, Sendable {
        /// acpmux through the host's socket and the page bridge.
        case acpmuxBridge = "acpmux-bridge"
        /// No daemon: the page runs its in-memory mock transcript.
        case mock
    }

    /// The coded fields: everything but ``connection``, which never reaches the page.
    private enum CodingKeys: String, CodingKey {
        case protocolVersion, transport, sessionId, newSession, newTab, cwd, draft, prompt, promptAttachments, promptTicket, harness, model, effort, peer, adopt, surface,
             linkScheme, sessionMustExist, revealTurn, subagentPane, chooseFolder, startKind, folderNeeded, pastTurns, machineName, localMachineName, githubRepository, harnesses, pickCloud, wake, place,
             workspaceContext, sandboxState, tab, cloudMachineID, cloudAccount, cloudHandoffs, cloudRepositoryAvailable, cloudStartHandoff, autoCloudStartKey, cloudStartResume, cloudTurnRewind, cloudFolderAdd
    }

    public var protocolVersion: Int
    public var transport: Transport
    /// The host's socket to open on `transport.open`. Not coded: the page never sees it.
    public var connection: AcpmuxConnection? = nil
    /// The session this pane shows, if it has one.
    public var sessionId: String?
    /// True for a pane opened as a new chat: the page does not fall back to
    /// the most recent session and creates one on the first prompt.
    public var newSession: Bool?
    /// Set for a tab opened as the new tab page; the page shows it until
    /// the tab becomes a chat, a terminal or a browser.
    public var newTab: AgentPaneNewTab?
    /// A new chat's working directory, sent with `session/new` (#16620).
    /// Pages that predate it ignore it, so the version stays the same.
    public var cwd: String?
    /// Text a new chat's composer starts with. Shown, never sent by itself.
    public var draft: String?
    /// A new chat's first prompt, sent by the page once it connects.
    /// Pages that predate it ignore it (the chat just stays empty).
    public var prompt: String?
    /// The seeded prompt's attachments after the host copied any referenced files to this machine.
    public var promptAttachments: [JSONValue]?
    /// The single-use gesture ticket of ``prompt`` when a person's own action (or onboarding's
    /// first task) seeded it (cx-k21v gap 4): the page sends the prompt with this promptId and
    /// ticket (`_meta.cmuxGesture`), as a prompt held for the trust answer. Nil for a prompt the
    /// CLI, MCP or a script seeded: the relay refuses it and it waits in the composer.
    public var promptTicket: PromptTicket?
    /// True for a chat opened for its workspace (Cmd-I's chat dock, cx-ihyx2): the page adds the
    /// workspace context to the chat's first prompt (`_meta.acpmux.context`), hidden from the
    /// transcript. Pages that predate it send the prompt without it.
    public var workspaceContext: Bool?
    public nonisolated struct PromptTicket: Codable, Sendable, Equatable {
        public var promptId: String
        public var ticket: String
    }
    /// The harness a new chat starts on before `prompt` is sent. Pages that
    /// predate it ignore it (the chat starts on the default harness).
    public var harness: String?
    /// The model a new chat starts on before its first prompt.
    public var model: String?
    /// The effort a new chat starts on with ``model`` (a Cloud start's picker, ``AgentPaneSeed/effort``).
    public var effort: String?
    /// A validated acpmux peer selected by the New Agent Chat action.
    public var peer: String?
    /// An outside chat the page resumes on connect. Pages that predate it
    /// ignore it and open an empty chat, so the version stays the same.
    public var adopt: AgentPaneAdopt?
    /// Where the page is shown when it is not a pane tab (`"quick"`: the
    /// quick panel's compact composer). Pages that predate it ignore it.
    public var surface: AgentPaneSurface?
    /// This build's URL scheme (`cmux`, `cmux-dev`, `cmux-dev-<tag>`), for
    /// the links the page copies (`links.ts` `sessionLink`). Pages that
    /// predate it ignore it.
    public var linkScheme: String?
    /// True whenever `sessionId` is set (a tab's recorded session): it must
    /// exist. When the daemon has no such session, or it goes away, the page
    /// says so instead of showing another session, and marks nothing seen.
    /// Pages that predate it fall back as before.
    public var sessionMustExist: Bool?
    /// The turn a `cmux://session/<id>#turn-<turnId>` link names: the page
    /// scrolls to it once its row renders, and gives up quietly after a few
    /// seconds. Handed out once.
    public var revealTurn: String?
    /// The subagent this tab's page showed last (``AgentPaneShownSubagent``): a fresh page of a
    /// subagent's pane (a crash, a reload) opens on it, never as its chat. Only `ready` carries it.
    public var subagentPane: String?
    /// True for a new chat in a workspace without a folder: it starts in the workspace's
    /// agent-home folder, and the page offers "Choose Folder…" (`workspace.chooseFolder`,
    /// AGENT-CWD-FOR-FOLDERLESS-WORKSPACE). Pages that predate it ignore it.
    public var chooseFolder: Bool?
    /// Which rule gave a new chat's folder (`cwd`): `seed`, `chosen`, `workspace` or `agent_home`,
    /// the store's answer (`workspace.agent_start.get`, cx-9aps). The page shows it; pages that
    /// predate it ignore it.
    public var startKind: String?
    /// A chat that opened without its folder (cx-nn3e.1): the page explains it above the composer
    /// and offers Choose Folder (`chat.folder.choose`). Pages that predate it ignore it.
    public var folderNeeded: FolderNeeded?

    public nonisolated struct FolderNeeded: Codable, Sendable, Equatable {
        public var reason: String
    }
    /// True for a page opened by Integrate a Harness… (cx-uj5g8): it shows its Harnesses page.
    /// Handed out once. Pages that predate it ignore it.
    public var harnesses: Bool?
    /// True for a page New Cloud Chat opened (`AgentPaneSeed.picksCloud`): it picks Cloud for its
    /// new chat once Cloud is offered. Handed out once. Pages that predate it ignore it.
    public var pickCloud: Bool?
    /// The one-time token of the page whose `/side --on cloud` or `/cd --on cloud` opened this New
    /// Cloud Chat (``AgentPaneSeed/cloudStartHandoff``). Handed out once. Pages that predate it ignore it.
    public var cloudStartHandoff: String?
    /// UUID of the Auto placement that started this Cloud chat. Handed out once with its prompt.
    public var autoCloudStartKey: String?
    /// The Cloud start this pane's earlier page sent, still running or ended unseen (``AgentPaneCloudStartResume``): a
    /// page built again shows it, never an empty New Tab. Pages that predate it ignore it.
    public var cloudStartResume: AgentPaneCloudStartResume?
    /// The past turns of the device-wide chat a new chat opened for (cx-khns1): the page shows
    /// them read-only until the chat has a session. Pages that predate it ignore it.
    public var pastTurns: [AgentPanePastTurn]?
    /// Provider VM ID resolved by the native tab host, never a daemon registry UUID.
    public var cloudMachineID: String?
    /// Account and team that own this Cloud chat; absence never proves deletion.
    public var cloudAccount: [String?]?
    /// True when this app opens the chat's hand-off turns (`cloud.handoffTurn`).
    public var cloudHandoffs: Bool?
    /// True when this pane has an authenticated cmux-tui route for Cloud repository actions.
    public var cloudRepositoryAvailable: Bool?
    /// The prompt row ids (`user-<seq>`) whose turn has a whole-machine Cloud checkpoint taken
    /// before it (`chat.rewindTurn {rowId}`; `chat.turnCheckpoint {afterSeq}` saves one): present
    /// only for a signed-in Cloud chat with `cloud.turnCheckpoints` on. Pages that predate it ignore it.
    public var cloudTurnRewind: [String]?
    /// True when Sources offers Add Folder for this Cloud chat (`cloud.folder.add`, setting
    /// `cloud.addFolderLive`, on by default). Pages that predate it ignore it.
    public var cloudFolderAdd: Bool?
    /// This Mac's name (System Settings > General > Sharing), for the composer's location row.
    /// Pages that predate it ignore it.
    public var machineName: String?
    /// The name of the machine whose acpmux the page talks to, where the environment picker's local row
    /// starts a chat: this Mac, even when ``machineName`` names the machine a seeded chat runs on (a peer
    /// or a Cloud machine), or the machine a remote route attaches the page to. Pages that predate it ignore it.
    public var localMachineName: String?
    /// The local workspace's GitHub `origin`, used to link bare issue references in prose.
    public var githubRepository: String?
    /// What a hidden chat's released page held that acpmux does not (``AgentPaneWakeState``): the
    /// page built when it shows again puts it back. Handed out once. Pages that predate it ignore it.
    public var wake: AgentPaneWakeState?
    /// Where the reader left the chat in this tab (``AgentPaneScrollAnchors``), on a fresh page's
    /// reply: the page read it with `chat.scrollAnchor.get`, a round trip raced against 250 ms,
    /// before it connected to acpmux. Nil with no place store: the page asks, as before. Pages
    /// that predate it ignore it and ask.
    public var place: Place?

    /// A chat's place in a tab: ``scrollAnchor`` nil is none kept, and the chat opens at its latest message.
    public nonisolated struct Place: Codable, Sendable, Equatable {
        public var scrollAnchor: AgentPaneScrollAnchor?

        /// The place the app's store keeps for chat `session` in tab `tab`; nil with no chat or no store.
        @MainActor
        public init?(session: String?, tab: String?) {
            guard let session, let anchors = AgentPaneScrollAnchors.shared else { return nil }
            scrollAnchor = anchors.anchor(for: session, tab: tab)
        }
    }
    /// This app answers `sandbox.state` (``AgentPaneSandboxRuns``, hq#3367): the page reads the tab's
    /// Sandboxed send only when it is set. Pages that predate it ignore it.
    public var sandboxState: Bool? = true
    /// The tab the page is (``AgentPaneModel/tabKey``): the page keeps its Session Info by it, so two
    /// tabs of one chat keep their own. A page a tab adopts later hears it then (`acpmux-pane-tab`).
    /// Pages that predate it ignore it and keep it by chat.
    public var tab: String?

    public init(transport: Transport, connection: AcpmuxConnection? = nil, sessionId: String? = nil, newSession: Bool? = nil) {
        protocolVersion = Self.currentVersion
        self.transport = transport
        self.connection = connection
        self.sessionId = sessionId
        self.newSession = newSession
    }

    public static let mock = AgentPaneHandshake(transport: .mock)

    /// A handshake for a live daemon: the page gets the bridge transport, the host keeps `connection`.
    public static func acpmux(_ connection: AcpmuxConnection, sessionId: String?) -> AgentPaneHandshake {
        AgentPaneHandshake(transport: .acpmuxBridge, connection: connection,
                           sessionId: sessionId, newSession: sessionId == nil ? true : nil)
    }
}
