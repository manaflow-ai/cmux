import CmuxNextCompat
public import Foundation
import os

/// One agent chat tab of a session daemon, attached over a dedicated daemon connection
/// (`agent-session-attach-v1`, cmux-tui/spec/commands.md "Agent session attach"): how the app
/// shows a chat whose acpmux runs on the daemon's machine. A separate socket from the control
/// connection, so a long transcript replay never delays the tree.
///
/// Connects on the first attach. A dropped connection ends the attachment (`closed`), and the
/// page reconnects with a fresh client and replays from the newest seq it holds. Nothing here
/// names a session, a folder or a command: the daemon pins the session from its tab record.
public actor AgentSessionAttachClient {
    public typealias EndpointProvider = @Sendable () async throws -> DaemonEndpoint
    /// One push for the attachment: `agent-session-record`, `-permission`, `-changed`, `-presence` or `-closed`, with
    /// the line's JSON object.
    public typealias EventHandler = @Sendable (_ event: String, _ line: Data) -> Void

    /// How the daemon attachment is used. Observation has its own capability and command so a
    /// missing observer feature can never silently fall back to a writable attach.
    public enum Mode: Sendable, Equatable {
        case attach
        case observe

        var capability: String {
            switch self {
            case .attach: return DaemonCapability.agentSessionAttach.rawValue
            case .observe: return DaemonCapability.agentSessionObserve.rawValue
            }
        }

        var command: String {
            switch self {
            case .attach: return "agent-session-attach"
            case .observe: return "agent-session-observe"
            }
        }

        var clientInfoKind: String { command }
        var clientInfoName: String {
            switch self {
            case .attach: return "cmux-next agent attach"
            case .observe: return "cmux-next agent observer"
            }
        }

        var unsupportedMessage: String {
            let feature = self == .observe ? "agent session observation" : "agent session attach"
            return "the daemon does not serve \(feature)"
        }
    }

    public static let capability = DaemonCapability.agentSessionAttach.rawValue
    /// `credentials: {env}` on `agent-session-start` and the `agent-session-credentials` refresh: the owner's model
    /// credential for a Cloud chat's agent (cmux-tui `agent_session_start.rs`, model-connections.md Revision 2). Served
    /// only on the owner's own Cloud VM, so it is no ``DaemonCapability`` case: this Mac's bundled daemon never lists it.
    public static let startCredentialsCapability = "agent-session-start-credentials-v1"
    /// A Codex credential (an OpenAI key or a ChatGPT sign-in's token) reaches Codex on that machine: its acpmux puts the
    /// provider override after `app-server`, where codex keeps it (cmux#45774; cmux-tui `agent_session_start.rs`). An older
    /// one advertises ``startCredentialsCapability`` yet drops the override, and the chat runs on no key. Served beside it.
    public static let startCodexCredentialsCapability = "agent-session-start-codex-credentials-v1"
    /// The machine can take a Revision 3 endpoint credential with a start.
    public static let startEndpointCredentialsCapability = "agent-session-start-endpoint-credentials-v1"
    public static let startSubscriptionCredentialsCapability = "agent-session-start-subscription-credentials-v1"

    private static func isChatGPTRefresh(_ env: [String: String]) -> Bool {
        env.count == 1 && env["CMUX_CHATGPT_ACCESS_TOKEN"] != nil
    }

    private static func needsSubscriptionCapability(_ credentials: [String: String]?) -> Bool {
        credentials?["CMUX_GROK_PLAN_ACCESS_TOKEN"] != nil || credentials?["CMUX_COPILOT_GITHUB_TOKEN"] != nil
    }

    /// A start reached a machine that needs an update to take its endpoint credential.
    public static let endpointCredentialsUnsupported = "app.endpoint_credentials_update"

    /// The non-secret metadata sent with the endpoint key.
    public struct LaunchEndpoint: Decodable, Sendable, Equatable {
        public enum Kind: String, Decodable, Sendable {
            case anthropic
            case openAI = "openai"
        }

        public let kind: Kind
        public let baseUrl: String
        public let models: [String]

        public init(kind: Kind, baseUrl: String, models: [String]) {
            self.kind = kind
            self.baseUrl = baseUrl
            self.models = models
        }

        var wire: [String: any Sendable] {
            ["kind": kind.rawValue, "baseUrl": baseUrl, "models": models]
        }
    }

    private static func needsKeyWithdrawal(_ endpoint: LaunchEndpoint?, _ credentials: [String: String]?) -> Bool {
        endpoint != nil || credentials?["ANTHROPIC_API_KEY"] != nil || credentials?["OPENAI_API_KEY"] != nil
            || hasNativeCloudKey(credentials)
    }

    private static func hasNativeCloudKey(_ credentials: [String: String]?) -> Bool {
        credentials?["GEMINI_API_KEY"] != nil || credentials?["GOOGLE_API_KEY"] != nil || credentials?["XAI_API_KEY"] != nil
    }

    /// The refusal of a Codex start that carries a credential to a daemon without ``startCodexCredentialsCapability``,
    /// before it is sent; `AgentRemoteStartRefusal.olderDaemonCodes` updates the machine and starts again.
    public static let codexCredentialsUnsupported = "app.codex_credentials_update"
    /// The capability a start of `harness` needs to carry the owner's model credential: a Codex one needs
    /// ``startCodexCredentialsCapability``, every other one ``startCredentialsCapability``.
    public static func credentialsCapability(harness: String?, nativeKey: Bool = false, subscription: Bool = false) -> String {
        if subscription { return startSubscriptionCredentialsCapability }
        if nativeKey { return Self.boundCredentialsCapability }
        return harness == "codex" ? startCodexCredentialsCapability : startCredentialsCapability
    }
    /// A Cloud machine's running link id while its connect answer says the caller owns it, else nil
    /// (`CloudLinkSession.ownerLink`).
    public typealias OwnerLink = @Sendable () async -> Int?
    /// Whether a Cloud machine's link says it is a teammate's (`CloudMachineLinks.teammate`).
    public typealias Teammate = @Sendable () async -> Bool
    /// Asked once when a connection fails (its endpoint, its socket or its handshake): true once
    /// the machine's link came back, and the connection is tried once more.
    public typealias Reconnect = @Sendable () async -> Bool

    private let surface: UInt64
    private let mode: Mode
    private let endpoint: EndpointProvider
    private let reconnect: Reconnect?
    private let requestTimeout: Duration
    /// The person's display name for a Cloud team member's connection (`agent-session-member-v1`).
    private let personName: String?
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "agent-attach")
    private var transport: LineTransport?
    private var connecting: Task<(LineTransport, Served), any Error>?
    private let handler = HandlerBox()
    /// The newest ``attach(afterSeq:beforeSeq:limit:kinds:events:)``, which the next one waits for.
    private var attachTail: Task<Void, Never>?
    private var closed = false
    /// A quiet try (``sharedConnection(quiet:)``) lost its connection in its handshake and told no
    /// one yet.
    private var quietLoss = false
    /// What ``transport``'s daemon serves, read from its own `identify` on that connection and
    /// replaced only together with it.
    private var served = Served()
    /// Counts the connections this client began to make (``connect(quiet:)``).
    private var connectsBegun = 0
    /// The newest connection made: its number in ``connectsBegun`` and whether its close tells
    /// the attachment (cleared to retire it silently).
    private var newest: (transport: ObjectIdentifier, number: Int, tells: OSAllocatedUnfairLock<Bool>)?

    /// An owner Cloud start can select the machine's Claude sign-in.
    public static let startClaudeMachineLoginCapability = "agent-session-start-claude-machine-login-v1"
    /// Owner Cloud VM only (cmux-tui-core `serves_owner_cloud_start`): credential writes name the tab's durable session.
    public static let boundCredentialsCapability = "agent-session-bound-credentials-v1"
    /// Owner Cloud VM only: the owner's Mac withdraws credentials by scoped binding, also with no tab.
    public static let credentialWithdrawalCapability = "agent-session-credential-withdrawal-v1"
    public static let startClaudeTeamRouteCapability = "agent-session-start-claude-team-route-v1"

    /// An explicit Claude credential source for a new owner Cloud chat.
    public enum ClaudeAuth: Equatable, Sendable {
        case own, team

        public var capability: String {
            switch self {
            case .own: AgentSessionAttachClient.startClaudeMachineLoginCapability
            case .team: AgentSessionAttachClient.startClaudeTeamRouteCapability
            }
        }
    }

    private static let credentialReattachCapability = "agent-session-credential-reattach-v1"

    private struct Served: Sendable {
        /// `agent-session-start-v1`.
        var start = false
        /// `agent-session-start-no-cwd-v1`.
        var startNoCwd = false
        /// `agent-session-trust-v1`.
        var trust = false
        /// `agent-session-start-keyed-reason-v1`.
        var keyedReason = false
        /// `agent-session-start-vm-kind-v1`.
        var vmKind = false
        /// `agent-session-start-model-v1`.
        var model = false
        /// `agent-session-start-permission-mode-v1`.
        var permissionMode = false
        /// `agent-session-start-mode-v1`.
        var startMode = false
        /// `agent-session-start-credentials-v1`.
        var credentials = false
        /// `agent-session-start-codex-credentials-v1`.
        var codexCredentials = false
        var endpointCredentials = false
        var subscriptionCredentials = false
        var credentialReattach = false
        var boundCredentials = false
        var credentialWithdrawal = false
        var claudeMachineLogin = false
        var claudeTeamRoute = false
        /// `agent-session-trust-vm-kind-v1`.
        var trustVMKind = false
        /// `agent-session-prewarm-trust-v1`.
        var prewarmTrust = false
        /// `agent-session-children-v1`.
        var children = false
        /// `agent-session-fork-v1`.
        var fork = false
        /// `agent-session-fork-live-v1`.
        var forkLive = false
        /// `agent-session-side-v1`.
        var side = false
        /// `agent-session-presence-v1`.
        var presence = false
        /// `agent-session-attention-v1`.
        var attention = false
        /// `agent-session-folders-v1`.
        var folders = false
        /// `agent-session-settings-v1`.
        var settings = false
        /// `agent-session-login-v1`.
        var login = false
        /// `agent-session-login-machine-v1`.
        var loginMachine = false
        var loginSettings = false
        /// `agent-session-content-v1`.
        var content = false
        /// `agent-session-context-v1`.
        var context = false
        /// `agent-session-steer-v1`.
        var steer = false
        /// `agent-session-queue-decision-v1`.
        var queueDecision = false
        /// `agent-session-btw-v1`.
        var btw = false
        /// `agent-session-page-bytes-v1`.
        var pageBytes = false
        /// `agent-session-host-call-v1` (cmux#66086).
        var hostCall = false
    }

    /// A start that needs the app's person key in that machine's acpmux (cx-0w0jj): `instance`
    /// is the acpmux run the app holds a key for, nil when it holds none.
    public struct PersonKey: Sendable, Equatable {
        public var instance: String?
        public init(instance: String?) { self.instance = instance }
    }

    /// `surface`: the tab's surface id in the daemon's store.
    /// `reconnect`: asked when a connection fails (``Reconnect``); nil, never tried again.
    /// `requestTimeout`: how long a call may go with no byte moving on its connection (``TransportProgress``),
    /// not how long it may take: a prompt with a large image keeps going while it uploads. Default 30 s so
    /// attaching to a waking Cloud VM booting acpmux / Claude Code does not prematurely fail at 10 s.
    public init(surface: UInt64, requestTimeout: Duration = .seconds(30), mode: Mode = .attach,
                reconnect: Reconnect? = nil, personName: String? = nil, endpoint: @escaping EndpointProvider) {
        self.surface = surface
        self.personName = personName
        self.mode = mode
        self.endpoint = endpoint
        self.reconnect = reconnect
        self.requestTimeout = requestTimeout
    }

    /// Subscribes and returns the attach page's JSON. Pushes go to `events` from then on.
    /// `maxBytes`: the page's byte budget, sent only to a daemon that serves
    /// `agent-session-page-bytes-v1` (an older one would refuse the field).
    public func attach(afterSeq: UInt64?, beforeSeq: UInt64?, limit: Int?, kinds: [String]?, maxBytes: Int? = nil,
                       events: @escaping EventHandler) async throws -> Data {
        // One attach at a time: the daemon refuses a second attach of the tab while the first still
        // connects (its slot is reserved: `agent_session.limit`, "too many attached agent tabs"), and
        // the remote wire asks two at once (the page's session list and its attach, sent together
        // since #27755). The later one waits and is then a page of the live attachment.
        let previous = attachTail
        let command = mode.command
        // task-owner: this attach; the next attach waits on it, and the caller's cancel cancels it
        let task = Task {
            await previous?.value
            // A caller that cancelled while this attach waited gets nothing sent and keeps no
            // handler: the earlier attach's pushes still go to its own.
            try Task.checkCancellation()
            self.handler.set(events)
            let (transport, served) = try await self.liveConnection()
            return try await self.call(command, self.page(afterSeq, beforeSeq, limit, kinds,
                                                          maxBytes: served.pageBytes ? maxBytes : nil), on: transport)
        }
        attachTail = Task { _ = await task.result }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    public func events(afterSeq: UInt64?, beforeSeq: UInt64?, limit: Int?, kinds: [String]?,
                       maxBytes: Int? = nil) async throws -> Data {
        let (transport, served) = try await liveConnection()
        return try await call("agent-session-events", page(afterSeq, beforeSeq, limit, kinds,
                                                           maxBytes: served.pageBytes ? maxBytes : nil), on: transport)
    }

    /// `agent-session-start` (`agent-session-start-v1`): the daemon starts a new chat for the tab
    /// in its own machine's acpmux (policy `ask`) and binds it; returns the new session id. A
    /// daemon that does not serve the verb is refused here (`agent_session.start_unsupported`),
    /// so no start ever falls back to another machine.
    ///
    /// With `personKey` the daemon starts only when its acpmux holds that key, else it refuses with
    /// `agent_session.needs_keyed_start` and its facts in ``AgentSessionAttachError/details``. A
    /// daemon without `agent-session-start-keyed-reason-v1` gets no such param (it would refuse it).
    ///
    /// An explicit `model` requires `agent-session-start-model-v1`; older daemons retain the
    /// existing cwd/harness start when no model was requested.
    ///
    /// `startMode`: the person's mode pick, sent only to the caller's own Cloud VM (`ownerLink`)
    /// whose daemon lists `agent-session-start-mode-v1`. An older machine starts without it, in
    /// its own start mode, and the chat's reported mode then names that.
    ///
    /// `ownerLink`: set for a Cloud machine (from the app's own record of it, never the guest's).
    /// A chat starts there only while it gives the same link id before the connection and as the
    /// start is sent (the link's attach answer said the signed-in caller owns the machine, and
    /// that link still runs), through any daemon; a link that came up while the start connected is
    /// asked again on the live connection (``ownedConnection(_:check:)``), and anything else is
    /// refused here (`agent_session.host_unverified`). The daemon then gets `vm_kind: "owner"` when this
    /// connection's own `identify` lists `agent-session-start-vm-kind-v1`. The start goes over
    /// that same connection, checked before it: if it ended meanwhile the start fails, never
    /// goes out over a new one.
    public func start(cwd: String?, harness: String?, homeConfirmed: Bool = false, personKey: PersonKey? = nil,
                      ownerLink: OwnerLink? = nil, model: String? = nil, permissionMode: String? = nil, startMode: String? = nil,
                      credentials: [String: String]? = nil, launchEndpoint: LaunchEndpoint? = nil,
                      credentialConnection: String? = nil, claudeAuth: ClaudeAuth? = nil) async throws -> String {
        guard mode == .attach else {
            throw AgentSessionAttachError(code: Self.startUnsupported, message: "a read-only agent session cannot start a chat")
        }
        let (transport, served, callerOwnsVM) = try await ownedConnection(ownerLink) { served in
            guard served.start else {
                throw AgentSessionAttachError(code: Self.startUnsupported, message: "the daemon does not serve agent session start")
            }
            guard model == nil || served.model else {
                throw AgentSessionAttachError(code: Self.startUnsupported, message: "the daemon does not support choosing a start model")
            }
            guard !Self.needsSubscriptionCapability(credentials) || (served.subscriptionCredentials && served.credentials && served.vmKind) else {
                throw AgentSessionAttachError(code: Self.endpointCredentialsUnsupported, message: "the daemon does not take subscription credentials")
            }
            guard launchEndpoint == nil || (served.endpointCredentials && served.credentials && served.vmKind) else {
                throw AgentSessionAttachError(code: Self.endpointCredentialsUnsupported, message: "the daemon does not take endpoint credentials")
            }
            // A saved API key can be turned off for Cloud. Persist its binding for reattach.
            // Read-only endpoint profiles can serve Cloud without a Settings toggle or a binding.
            guard !Self.needsKeyWithdrawal(launchEndpoint, credentials)
                    || (served.boundCredentials && served.credentialReattach
                        && (launchEndpoint != nil || credentialConnection?.contains(":") == true)) else {
                throw AgentSessionAttachError(code: Self.endpointCredentialsUnsupported, message: "the Cloud key requires credential withdrawal and a saved connection binding")
            }
            if let claudeAuth {
                let supportsAuth = claudeAuth == .own ? served.claudeMachineLogin : served.claudeTeamRoute
                guard supportsAuth, served.vmKind, ownerLink != nil else {
                    throw AgentSessionAttachError(code: Self.endpointCredentialsUnsupported, message: "the daemon does not support selecting Cloud Claude authentication")
                }
            }
            guard credentialConnection == nil || served.credentials && served.vmKind else {
                throw AgentSessionAttachError(code: Self.endpointCredentialsUnsupported, message: "the daemon does not take model credentials")
            }
            let chatGPT = credentials.map(Self.isChatGPTRefresh) == true
            guard !chatGPT || (served.credentials && served.vmKind),
                  credentials == nil || !(harness == "codex" || chatGPT) || served.codexCredentials else {
                throw AgentSessionAttachError(code: Self.codexCredentialsUnsupported, message: "the machine's cmux would drop the Codex credential")
            }
        }
        let connection = credentialConnection.map { served.boundCredentials ? $0 : String($0.prefix(while: { $0 != ":" })) }
        guard claudeAuth == nil || callerOwnsVM else { throw Self.notOwner }
        let params = Self.startParams(cwd: cwd, harness: harness, homeConfirmed: homeConfirmed, personKey: personKey,
                                      servesKeyedReason: served.keyedReason, callerOwnsVM: callerOwnsVM, servesVMKind: served.vmKind,
                                      model: model, servesModel: served.model, servesPermissionMode: served.permissionMode, permissionMode: permissionMode,
                                      startMode: startMode, servesStartMode: served.startMode,
                                      servesCredentials: served.credentials, credentials: credentials, servesBoundCredentials: served.boundCredentials,
                                      servesEndpointCredentials: served.endpointCredentials, launchEndpoint: launchEndpoint,
                                      credentialConnection: served.credentialReattach ? connection : nil,
                                      claudeAuth: claudeAuth)
        guard !transport.isClosed else {
            throw AgentSessionAttachError(code: "agent_session.closed", message: "the connection ended before the start was sent")
        }
        let data = try await call("agent-session-start", params, timeout: Self.startTimeout, on: transport)
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let session = object["session"] as? String, !session.isEmpty else {
            throw AgentSessionAttachError(code: "agent_session.refused", message: "agent-session-start answered no session")
        }
        if let timings = Self.machineTimings(object["timings_ms"]) { Self.startLogger.info("cloud start machine: \(timings, privacy: .public)") }
        startPhases = Self.machinePhases(object["timings_ms"])
        return session
    }

    /// The machine-side phases of this client's last start (``machinePhases(_:)``), for the run that started it
    /// (`cloud start-session`'s `stages_ms`); nil when its daemon sent none.
    public private(set) var startPhases: [String: Int]?

    /// `agent-session-prewarm` (cmux-tui `agent_session_prewarm.rs`, cmux#45953): served only on the owner's own Cloud
    /// VM, so it is no ``DaemonCapability`` case, as ``startCredentialsCapability``.
    public static let prewarmCapability = "agent-session-prewarm-v1"

    /// ``prewarm(cwd:harness:ownerLink:model:permissionMode:startMode:credentials:launchEndpoint:)`` with no folder: the daemon makes the
    /// chat's own `~/chats/<id>` (the folder a no-folder start of the tab runs in) and warms the agent there. An older
    /// daemon refuses a prewarm without a folder, so none is sent to it.
    public static let prewarmChatFolderCapability = "agent-session-prewarm-chat-folder-v1"

    /// ``prewarm(cwd:harness:ownerLink:model:permissionMode:startMode:credentials:launchEndpoint:claudeAuth:)`` with the start's Claude auth
    /// choice, which the machine's acpmux keys the warmed agent by: every Claude Cloud start names one, so a prewarm without it warmed
    /// an agent that start never took. An older daemon would warm the plain agent instead, so none is sent to it.
    public static let prewarmClaudeAuthCapability = "agent-session-prewarm-claude-auth-v1"

    /// ``prewarmAnswer(cwd:harness:ownerLink:model:permissionMode:startMode:credentials:launchEndpoint:credentialConnection:claudeAuth:trustCopied:)``
    /// with `trustCopied`: the daemon records the copied folder's trust (what ``trust(cwd:level:homeConfirmed:ownerLink:)`` sends
    /// for it) and warms behind it over the one call. An older daemon ignores the field and refuses the untrusted folder, so it is
    /// sent only where this is served.
    public static let prewarmTrustCapability = "agent-session-prewarm-trust-v1"

    /// Warms the agent a coming ``start(...)`` will run on the owner's own Cloud VM, keyed by the same ``startParams`` (a different start runs cold).
    /// Saved API keys and Claude tokens prewarm only with a connection binding for withdrawal; never sent to a teammate's machine.
    public func prewarm(cwd: String?, harness: String?, ownerLink: @escaping OwnerLink, model: String? = nil, permissionMode: String? = nil,
                        startMode: String? = nil, credentials: [String: String]? = nil, launchEndpoint: LaunchEndpoint? = nil,
                        credentialConnection: String? = nil, claudeAuth: ClaudeAuth? = nil) async throws -> Bool {
        try await prewarmAnswer(cwd: cwd, harness: harness, ownerLink: ownerLink, model: model, permissionMode: permissionMode, startMode: startMode,
                                credentials: credentials, launchEndpoint: launchEndpoint, credentialConnection: credentialConnection, claudeAuth: claudeAuth).accepted
    }

    /// ``prewarm(cwd:harness:ownerLink:model:permissionMode:startMode:credentials:launchEndpoint:credentialConnection:claudeAuth:)``, answering
    /// also whether the daemon recorded the copied folder's trust (`trustCopied`, ``prewarmTrustCapability``): `trusted` is false for any
    /// prewarm that was not sent, was refused or did not carry it, and the caller then records the trust itself.
    public func prewarmAnswer(cwd: String?, harness: String?, ownerLink: @escaping OwnerLink, model: String? = nil, permissionMode: String? = nil,
                              startMode: String? = nil, credentials: [String: String]? = nil, launchEndpoint: LaunchEndpoint? = nil,
                              credentialConnection: String? = nil, claudeAuth: ClaudeAuth? = nil, trustCopied: Bool = false) async throws -> (accepted: Bool, trusted: Bool) {
        let needsBinding = Self.needsKeyWithdrawal(launchEndpoint, credentials) || credentials?["ANTHROPIC_AUTH_TOKEN"] != nil || credentials?["CLAUDE_CODE_OAUTH_TOKEN"] != nil
        guard mode == .attach, launchEndpoint == nil, !needsBinding || credentialConnection?.contains(":") == true, !trustCopied || cwd != nil else { return (false, false) }
        let (transport, served, callerOwnsVM) = try await ownedConnection(ownerLink) { served in
            guard served.start, model == nil || served.model else {
                throw AgentSessionAttachError(code: Self.startUnsupported, message: "the daemon does not serve this start")
            }
        }
        guard callerOwnsVM, !Self.needsSubscriptionCapability(credentials) || served.subscriptionCredentials,
              !needsBinding || (served.boundCredentials && served.credentialReattach),
              claudeAuth == nil || (credentials == nil && served.vmKind) else { return (false, false) }
        let connection = credentialConnection.map { served.boundCredentials ? $0 : String($0.prefix(while: { $0 != ":" })) }
        var params = Self.startParams(cwd: cwd, harness: harness, homeConfirmed: false, personKey: nil,
                                      servesKeyedReason: served.keyedReason, callerOwnsVM: callerOwnsVM, servesVMKind: served.vmKind,
                                      model: model, servesModel: served.model, servesPermissionMode: served.permissionMode, permissionMode: permissionMode,
                                      startMode: startMode, servesStartMode: served.startMode,
                                      servesCredentials: served.credentials, credentials: credentials, servesBoundCredentials: served.boundCredentials,
                                      servesEndpointCredentials: served.endpointCredentials, launchEndpoint: launchEndpoint,
                                      credentialConnection: served.credentialReattach ? connection : nil, claudeAuth: claudeAuth)
        let sendsTrust = trustCopied && served.prewarmTrust
        if sendsTrust { params["trust_copied"] = true }
        let data = try await call("agent-session-prewarm", params, timeout: requestTimeout, on: transport)
        let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return (answer?["accepted"] as? Bool == true, sendsTrust && answer?["trusted"] as? Bool == true)
    }

    /// `timings_ms`'s known phases as whole milliseconds (``machineTimings(_:)``'s names), `acpmux_started` and
    /// `session_new_warm` (the agent came warm from acpmux's pool; absent when the machine does not say) as 0 or 1.
    static func machinePhases(_ value: Any?) -> [String: Int]? {
        guard let timings = value as? [String: Any] else { return nil }
        var phases: [String: Int] = [:]
        for name in machinePhaseNames {
            if let ms = timings.first(where: { $0.key == name })?.value as? NSNumber { phases[name] = max(0, ms.intValue) }
        }
        if let started = timings.first(where: { $0.key == "acpmux_started" })?.value as? Bool { phases["acpmux_started"] = started ? 1 : 0 }
        if let warm = timings.first(where: { $0.key == "session_new_warm" })?.value as? Bool { phases["session_new_warm"] = warm ? 1 : 0 }
        return phases.isEmpty ? nil : phases
    }
    static let machinePhaseNames = ["keyed_gate", "acpmux_connect", "checks", "session_new", "settle", "bind", "total", "agent_home"]

    /// The `cloud` category the Cloud probe's log stream reads (cmuxterm-hq cloud_chat_app_probe.py APP_LOG_PREDICATE).
    private static let startLogger = Logger(subsystem: "com.cmuxterm.app.next", category: "cloud.start")

    /// The start's machine-side phases (`timings_ms`, cmux-tui-core agent_session_start.rs `StartTimings`) as one
    /// line, `session_new 1800 ms, ...`, in the daemon's phase order; nil when the daemon sent none. Durations only.
    static func machineTimings(_ value: Any?) -> String? {
        guard let timings = value as? [String: Any] else { return nil }
        var parts = machinePhaseNames.compactMap { name in (timings.first { $0.key == name }?.value as? NSNumber).map { "\(name) \($0.int64Value) ms" } }
        guard !parts.isEmpty else { return nil }
        if let started = timings.first(where: { $0.key == "acpmux_started" })?.value as? Bool { parts.append("acpmux_started \(started ? "yes" : "no")") }
        if let warm = timings.first(where: { $0.key == "session_new_warm" })?.value as? Bool { parts.append("session_new_warm \(warm ? "yes" : "no")") }
        return parts.joined(separator: ", ")
    }

    /// The params of ``start(cwd:harness:homeConfirmed:personKey:ownerLink:)``: a param a daemon
    /// does not advertise is never sent (its `deny_unknown_fields` would refuse the start).
    static func startParams(cwd: String?, harness: String?, homeConfirmed: Bool, personKey: PersonKey?,
                            servesKeyedReason: Bool, callerOwnsVM: Bool, servesVMKind: Bool,
                            model: String? = nil, servesModel: Bool = false, servesPermissionMode: Bool = false, permissionMode: String? = nil,
                            startMode: String? = nil, servesStartMode: Bool = false,
                            servesCredentials: Bool = false, credentials: [String: String]? = nil, servesBoundCredentials: Bool = false,
                            servesEndpointCredentials: Bool = false, launchEndpoint: LaunchEndpoint? = nil,
                            credentialConnection: String? = nil, claudeAuth: ClaudeAuth? = nil) -> [String: any Sendable] {
        var params: [String: any Sendable] = [:]
        if let cwd { params["cwd"] = cwd }
        if let harness { params["harness"] = harness }
        if servesModel, let model, !model.isEmpty { params["model"] = model }
        if homeConfirmed { params["home_confirmed"] = true }
        if let personKey, servesKeyedReason {
            params["require_person_key"] = true
            if let instance = personKey.instance { params["person_instance"] = instance }
        }
        if callerOwnsVM, servesVMKind {
            params["vm_kind"] = "owner"
            if claudeAuth == .own { params["claude_machine_login"] = true }
            if claudeAuth == .team { params["claude_team_route"] = true }
        }
        // The person's start mode, which the daemon reads only on their own Cloud VM (`agent-session-start-permission-mode-v1`).
        if callerOwnsVM, servesPermissionMode, let mode = startPermissionMode(permissionMode) { params["permission_mode"] = mode }
        // The mode pick goes only with the owner word: the daemon applies it on the caller's own
        // Cloud VM and nowhere else.
        if callerOwnsVM, servesVMKind, servesStartMode, let startMode, !startMode.isEmpty { params["mode"] = startMode }
        // The owner's model credential, only over the owner answer of the link to their own Cloud VM
        // (`agent-session-start-credentials-v1`); anything else starts on the machine's own route.
        if callerOwnsVM, servesCredentials, let credentials, !credentials.isEmpty,
           launchEndpoint == nil || servesEndpointCredentials {
            var env = credentials
            // Use the legacy name only on older guests. Bound updates send the saved name as-is.
            if !servesBoundCredentials, !servesEndpointCredentials, launchEndpoint == nil, credentials.count == 1,
               let token = credentials["ANTHROPIC_AUTH_TOKEN"], token.hasPrefix("sk-ant-oat") {
                env = ["CLAUDE_CODE_OAUTH_TOKEN": token]
            }
            var payload: [String: any Sendable] = ["env": env]
            if let launchEndpoint { payload["endpoint"] = launchEndpoint.wire }
            if let credentialConnection { payload["connection"] = credentialConnection }
            params["credentials"] = payload
        }
        return params
    }

    /// `agents.defaultPermissionMode` as `agent-session-start` takes it (acpmux `normalize_permission_mode`): unset is
    /// acpmux's default, full access; nil (sent as nothing, so the start keeps `ask`) for a value acpmux does not know.
    static func startPermissionMode(_ setting: String?) -> String? {
        switch setting ?? "fullAccess" {
        case "fullAccess", "yolo", "full-access", "bypassPermissions": "fullAccess"
        case "standard": "standard"
        case "ask": "ask"
        default: nil
        }
    }

    /// `agent-session-trust` (`agent-session-trust-v1`): the trust of `cwd` on the daemon's machine
    /// (acpmux's `acp.trust.get` reply), or with `level` the person's answer recorded there
    /// (`acp.trust.set`). Only the person's own answer is ever sent (the pane's relay).
    ///
    /// `ownerLink`: as for ``start(cwd:harness:homeConfirmed:personKey:ownerLink:)``, the same rule:
    /// a Cloud machine's trust is asked or set only on the owner answer of the link the call goes
    /// over, through any daemon, with `vm_kind: "owner"` to one with `agent-session-trust-vm-kind-v1`.
    public func trust(cwd: String, level: String?, homeConfirmed: Bool = false, ownerLink: OwnerLink? = nil) async throws -> Data {
        guard mode == .attach else {
            throw AgentSessionAttachError(code: Self.startUnsupported, message: "a read-only agent session cannot change trust")
        }
        let (transport, served, callerOwnsVM) = try await ownedConnection(ownerLink) { served in
            guard served.trust else {
                throw AgentSessionAttachError(code: Self.startUnsupported, message: "the daemon does not serve agent session trust")
            }
        }
        var params: [String: any Sendable] = ["cwd": cwd]
        if let level { params["level"] = level }
        if homeConfirmed { params["home_confirmed"] = true }
        if callerOwnsVM, served.trustVMKind { params["vm_kind"] = "owner" }
        // The call goes over the connection its owner answer and capabilities were checked for.
        guard !transport.isClosed else {
            throw AgentSessionAttachError(code: "agent_session.closed", message: "the connection ended before the trust call was sent")
        }
        return try await call("agent-session-trust", params, on: transport)
    }

    /// `agent-session-credentials` (`agent-session-start-credentials-v1`): the owner's refreshed model
    /// credential for the chat this tab shows, which that machine's acpmux restarts the chat's agent on
    /// (resuming the chat); answers acpmux's `restart` (`now`, `afterTurn`, `none`). Sent only over the
    /// owner answer of the link to the owner's own Cloud VM (``ownedConnection(_:check:)``); refused
    /// here otherwise, never sent.
    public func updateCredentials(_ env: [String: String], sessionID: String, ownerLink: OwnerLink?, launchEndpoint: LaunchEndpoint? = nil) async throws -> String? {
        guard mode == .attach, ownerLink != nil else { throw Self.notOwner }
        let (transport, served, callerOwnsVM) = try await ownedConnection(ownerLink) { served in
            let legacyRefresh = Self.isChatGPTRefresh(env) && launchEndpoint == nil && served.codexCredentials && served.vmKind
            guard served.credentials, served.boundCredentials || legacyRefresh,
                  (!Self.needsSubscriptionCapability(env) || served.subscriptionCredentials),
                  (launchEndpoint == nil || served.endpointCredentials) else {
                throw AgentSessionAttachError(code: Self.startUnsupported, message: "the daemon does not take model credentials")
            }
        }
        guard callerOwnsVM else { throw Self.notOwner }
        guard !transport.isClosed else {
            throw AgentSessionAttachError(code: "agent_session.closed", message: "the connection ended before the credential was sent")
        }
        var params: [String: any Sendable] = ["env": env, "vm_kind": "owner"]
        if served.boundCredentials { params["session"] = sessionID }
        if let launchEndpoint { params["endpoint"] = launchEndpoint.wire }
        let data = try await call("agent-session-credentials", params, on: transport)
        return ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["restart"] as? String
    }

    /// Withdraws all copies of the scoped bindings on the owner's guest, even without a tab.
    package func withdrawCredentials(bindings: [String], ownerLink: @escaping OwnerLink) async throws {
        let (transport, served, callerOwnsVM) = try await ownedConnection(ownerLink) { _ in }
        guard callerOwnsVM else { throw Self.notOwner }
        guard served.credentialWithdrawal else { return }
        _ = try await call("agent-session-credentials", ["withdraw_bindings": bindings, "vm_kind": "owner"],
                           timeout: .seconds(65), on: transport)
    }

    /// The connection recorded by this tab's own session, read over the owner's link.
    public struct CredentialStatus: Decodable, Sendable {
        public let connection: String?
        public let held: Bool
        public let model: String?
        public let harness: String
        public let claudeTokenRecovery: String?
    }

    public func credentialStatus(sessionID: String, ownerLink: OwnerLink?) async throws -> CredentialStatus? {
        guard mode == .attach, ownerLink != nil else { throw Self.notOwner }
        let (transport, served, callerOwnsVM) = try await ownedConnection(ownerLink) { _ in }
        guard callerOwnsVM else { throw Self.notOwner }
        guard served.boundCredentials else { return nil }
        let data = try await call("agent-session-credentials", ["vm_kind": "owner", "session": sessionID], on: transport)
        return try JSONDecoder().decode(CredentialStatus.self, from: data)
    }

    /// How many times ``ownedConnection(_:check:)`` reads the owner answer around a connection.
    static let ownerAnswerReads = 3

    /// The live connection, what its daemon serves (`check` refuses what it lacks) and, for a
    /// Cloud machine, the owner answer of the link it goes over: the same id read before the
    /// connection began to be made and once it is live (``ownerAnswer(_:before:)``), so an owner
    /// answer never carries over to another link. When the reads differ, or the connection was
    /// made before the first read, the link came up or came back while the call connected (a new
    /// Cloud machine's first start, a down machine that reconnects on use): that connection is
    /// retired, telling no attachment, and both reads are taken again around a new one over the
    /// live link, at most ``ownerAnswerReads`` times, with no wait between. A client with an
    /// attachment keeps its connection and is refused instead. A link that never gives one owner
    /// answer twice in a row (no link, a team machine, a link that keeps restarting) is refused.
    private func ownedConnection(_ ownerLink: OwnerLink?, check: (Served) throws -> Void) async throws
        -> (LineTransport, Served, callerOwnsVM: Bool) {
        guard let ownerLink else {
            let (transport, served) = try await liveConnection()
            try check(served)
            return (transport, served, false)
        }
        for read in 1...Self.ownerAnswerReads {
            let before = await ownerLink()
            let begun = connectsBegun
            let (transport, served) = try await liveConnection()
            try check(served)
            let madeInside = newest.map { $0.transport == ObjectIdentifier(transport) && $0.number > begun } ?? false
            if madeInside, let owns = try? await Self.ownerAnswer(ownerLink, before: before) { return (transport, served, owns) }
            guard read < Self.ownerAnswerReads, handler.current == nil else { break }
            retire(transport)
        }
        throw Self.notOwner
    }

    /// Ends `transport` without telling the attachment it ended (``ownedConnection(_:check:)``).
    private func retire(_ transport: LineTransport) {
        if let newest, newest.transport == ObjectIdentifier(transport) { newest.tells.withLock { $0 = false } }
        if self.transport === transport { self.transport = nil }
        transport.close()
    }

    private static var notOwner: AgentSessionAttachError {
        AgentSessionAttachError(code: "agent_session.host_unverified", message: "the Cloud API did not say this machine is yours")
    }

    /// For a Cloud machine (`ownerLink` set): true when the link gives the same id now as `before`
    /// (read before the connection), so the owner answer is the one of the link the call goes over;
    /// refused otherwise. False for a machine that is not a Cloud one.
    private static func ownerAnswer(_ ownerLink: OwnerLink?, before: Int?) async throws -> Bool {
        guard let ownerLink else { return false }
        guard let before, await ownerLink() == before else { throw notOwner }
        return true
    }

    /// The code ``start(cwd:harness:)`` throws for a daemon without `agent-session-start-v1`.
    public static let startUnsupported = "agent_session.start_unsupported"
    public static let forkUnsupported = "agent_session.fork_unsupported"

    /// `steer`: into the running turn (`agent-session-steer-v1`); a daemon without it queues the
    /// prompt as before (it would refuse the field), and a link guest's is held whatever it says.
    public func prompt(id: String, text: String, steer: Bool = false) async throws -> Data {
        let (transport, served) = try await liveConnection()
        var params: [String: any Sendable] = ["prompt_id": id, "text": text]
        if steer, served.steer { params["steer"] = true }
        return try await call("agent-session-prompt", params, on: transport)
    }

    /// `agent-session-queue-approve`: the owner runs the held prompt `promptID` (its `turnID` and
    /// queue `revision` as the page saw them; a newer edit answers stale).
    public func queueApprove(promptID: String, turnID: String, revision: UInt64) async throws -> Data {
        let (transport, served) = try await liveConnection()
        guard served.queueDecision else { throw Self.queueDecisionUnsupportedError }
        return try await call("agent-session-queue-approve", ["prompt_id": promptID, "turn_id": turnID, "revision": revision], on: transport)
    }

    /// `agent-session-queue-decline`: the owner drops the held prompt `promptID`.
    public func queueDecline(promptID: String) async throws -> Data {
        let (transport, served) = try await liveConnection()
        guard served.queueDecision else { throw Self.queueDecisionUnsupportedError }
        return try await call("agent-session-queue-decline", ["prompt_id": promptID], on: transport)
    }

    /// The code a held-prompt decision gets from a daemon too old to take it.
    public static let queueDecisionUnsupported = "agent_session.queue_decision_unsupported"
    static var queueDecisionUnsupportedError: AgentSessionAttachError {
        AgentSessionAttachError(code: queueDecisionUnsupported, message: "Update cmux on that machine to approve held messages.")
    }

    /// Ordered ACP blocks; the owning daemon pins their session and validates their shape.
    public func prompt(id: String, content: Data, steer: Bool = false) async throws -> Data {
        let (transport, served) = try await liveConnection()
        let steered = steer && served.steer
        guard served.content else {
            // Older daemons still accept pasted text as plain text. Never discard media to
            // make a prompt fit the legacy contract, and never send a field they would refuse.
            guard let blocks = try JSONSerialization.jsonObject(with: content) as? [[String: Any]],
                  !blocks.isEmpty, blocks.allSatisfy({ $0["type"] as? String == "text" && $0["text"] is String }) else {
                throw AgentSessionAttachError(code: "agent_session.content_unsupported", message: "Update cmux on that machine to send attachments.")
            }
            let text = blocks.compactMap { $0["text"] as? String }.joined(separator: "\n\n")
            var params: [String: any Sendable] = ["prompt_id": id, "text": text]
            if steered { params["steer"] = true }
            return try await call("agent-session-prompt", params, on: transport)
        }
        var params: [String: any Sendable] = ["prompt_id": id]
        if steered { params["steer"] = true }
        return try await call("agent-session-prompt", params, json: ["content": content], on: transport)
    }

    public func cancel() async throws {
        _ = try await call("agent-session-cancel", [:])
    }

    /// `agent-session-permission`, with a question's `answers` and `annotations` (JSON objects)
    /// and the person's decision proof of a relayed allow when there is one (cx-0q7o): the daemon
    /// passes them to acpmux unchanged, and acpmux decides (an answer's proof covers both).
    public func permission(id: String, option: String, answers: Data? = nil, annotations: Data? = nil,
                           decisionNonce: String? = nil, personDecision: String? = nil) async throws {
        var params: [String: any Sendable] = ["permission_id": id, "option_id": option]
        if let decisionNonce, let personDecision {
            params["decision_nonce"] = decisionNonce
            params["person_decision"] = personDecision
        }
        _ = try await call("agent-session-permission", params, json: ["answers": answers, "annotations": annotations])
    }

    public func detach() async {
        _ = try? await call("agent-session-detach", [:])
    }

    /// `agent-session-children` (`agent-session-children-v1`): the chats the attached tab's session
    /// started on the daemon's machine (`{sessions}`, acpmux summaries); the attachment then
    /// streams their changes too. A daemon without the verb lists none.
    /// That machine's folders for a new chat (`agent-session-folders-v1`): its work folder
    /// (`default`, nil when it has none) and the folders under it. A daemon without the verb
    /// answers none (the app then asks the person for a folder).
    public func folders() async throws -> (work: String?, folders: [String]) {
        guard mode == .attach else { return (nil, []) }
        _ = try await liveTransport()
        guard served.folders else { return (nil, []) }
        let data = try await call("agent-session-folders", [:])
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let absolute = { (path: String) in path.hasPrefix("/") }
        let work = (object["default"] as? String).flatMap { absolute($0) ? $0 : nil }
        return (work, (object["folders"] as? [String] ?? []).filter(absolute))
    }

    /// Whether this daemon accepts an omitted cwd on `agent-session-start`.
    /// Older daemons require a folder and must keep the work-folder fallback.
    public func supportsNoCwd() async throws -> Bool {
        guard mode == .attach else { return false }
        _ = try await liveTransport()
        return served.startNoCwd
    }

    public func children() async throws -> Data {
        _ = try await liveTransport()
        guard served.children else { return Data(#"{"sessions":[]}"#.utf8) }
        return try await call("agent-session-children", [:])
    }

    /// `agent-session-fork` (`agent-session-fork-v1`): fork this attached chat through its
    /// latest completed turn, or as it is now with `throughSeq` nil (`agent-session-fork-live-v1`,
    /// its running turn going on). The daemon pins the source session from the attachment and the
    /// acpmux fork copies its transcript without changing the parent.
    public func fork(throughSeq: Int?, name: String? = nil) async throws -> (session: String, data: Data) {
        guard mode == .attach else {
            throw AgentSessionAttachError(code: Self.forkUnsupported, message: "a read-only agent session cannot fork a chat")
        }
        if let throughSeq, throughSeq <= 0 {
            throw AgentSessionAttachError(code: "agent_session.refused", message: "throughSeq must be positive")
        }
        _ = try await liveTransport()
        guard served.fork, throughSeq != nil || served.forkLive else {
            throw AgentSessionAttachError(code: Self.forkUnsupported, message: "the daemon does not serve agent session fork")
        }
        var params: [String: any Sendable] = throughSeq.map { ["through_seq": $0] } ?? ["live": true]
        if let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { params["name"] = name }
        let data = try await call("agent-session-fork", params)
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let session = object["sessionId"] as? String, !session.isEmpty else {
            throw AgentSessionAttachError(code: "agent_session.refused", message: "agent-session-fork answered no session")
        }
        return (session, data)
    }

    /// Whether the daemon forks this attached chat through a turn on its machine
    /// (`agent-session-fork-v1`); an observation never does.
    public func servesFork() async -> Bool {
        guard mode == .attach else { return false }
        return (try? await liveConnection())?.1.fork ?? false
    }

    /// Whether the daemon also forks this attached chat as it is now (`agent-session-fork-live-v1`).
    public func servesLiveFork() async -> Bool {
        guard mode == .attach else { return false }
        return (try? await liveConnection())?.1.forkLive ?? false
    }

    /// Whether the daemon opens a side chat of this attached chat on its machine
    /// (`agent-session-side-v1`); an observation never does.
    public func servesSide() async -> Bool {
        guard mode == .attach else { return false }
        return (try? await liveConnection())?.1.side ?? false
    }

    /// `agent-session-side` (`agent-session-side-v1`): New side chat and `/side [prompt]` of this
    /// attached chat. That machine's acpmux forks the tab's own session (`throughSeq` nil: as it is
    /// now, its turn going on), tags the fork the chat's side chat and sends it `prompt`; answers
    /// the daemon's `{sessionId, prompted, notSent?}` (`notSent`: why acpmux did not take `prompt`).
    public func side(throughSeq: Int?, prompt: String? = nil, promptID: String = UUID().uuidString.lowercased()) async throws -> Data {
        guard mode == .attach else {
            throw AgentSessionAttachError(code: Self.forkUnsupported, message: "a read-only agent session cannot open a side chat")
        }
        if let throughSeq, throughSeq <= 0 {
            throw AgentSessionAttachError(code: "agent_session.refused", message: "throughSeq must be positive")
        }
        _ = try await liveTransport()
        guard served.side else {
            throw AgentSessionAttachError(code: Self.forkUnsupported, message: "Update cmux on that machine to open a side chat there.")
        }
        var params: [String: any Sendable] = throughSeq.map { ["through_seq": $0] } ?? ["live": true]
        if let prompt {
            params["prompt"] = prompt
            params["prompt_id"] = promptID
        }
        let data = try await call("agent-session-side", params)
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let session = object["sessionId"] as? String, !session.isEmpty else {
            throw AgentSessionAttachError(code: "agent_session.refused", message: "agent-session-side answered no session")
        }
        return data
    }

    /// `agent-session-host-reply` (`agent-session-host-call-v1`, cmux#66086): this app's answer to call `callID`,
    /// its JSON `result`, or a refusal's code and message the agent reads.
    public func hostReply(callID: UInt64, result: Data?, errorCode: String?, errorMessage: String?) async throws {
        _ = try await liveTransport()
        guard served.hostCall else { return }
        var params: [String: any Sendable] = ["call_id": callID]
        if let errorCode {
            params["error"] = ["code": errorCode, "message": errorMessage ?? errorCode] as [String: String]
            _ = try await call("agent-session-host-reply", params)
        } else {
            _ = try await call("agent-session-host-reply", params, json: ["result": result ?? Data("{}".utf8)])
        }
    }

    /// `agent-session-typing` (`agent-session-presence-v1`): the person starts or stops typing in
    /// the attached chat. A daemon without the verb hears nothing (no one else is shown there).
    public func typing(_ on: Bool) async throws {
        _ = try await liveTransport()
        guard served.presence else { return }
        _ = try await call("agent-session-typing", ["on": on])
    }

    /// `agent-session-view` (`agent-session-presence-v1`): whether the person's window shows the
    /// attached chat now. A daemon without the verb keeps counting the attach as shown. Newer
    /// daemons also accept `attending` and `seenSeq` (`agent-session-attention-v1`) so a shown chat
    /// left while the person is away keeps the person's read cutover.
    public func view(_ visible: Bool, attending: Bool? = nil, seenSeq: UInt64? = nil) async throws {
        _ = try await liveTransport()
        guard served.presence else { return }
        var params: [String: any Sendable] = ["visible": visible]
        if served.attention {
            if let attending { params["attending"] = attending }
            if let seenSeq { params["seen_seq"] = seenSeq }
        }
        _ = try await call("agent-session-view", params)
    }

    /// The code the setting verbs throw for a daemon without `agent-session-settings-v1`.
    public static let settingsUnsupported = "agent_session.settings_unsupported"

    /// `agent-session-set-model` (`agent-session-settings-v1`): the attached chat's model, as
    /// acpmux's `session/set_model` on the tab's own session; acpmux's answer.
    public func setModel(_ modelId: String) async throws -> Data {
        try await setting("agent-session-set-model", ["model_id": modelId])
    }

    /// `agent-session-set-mode` (`agent-session-settings-v1`): acpmux's `session/set_mode`.
    public func setMode(_ modeId: String) async throws -> Data {
        try await setting("agent-session-set-mode", ["mode_id": modeId])
    }

    /// `agent-session-set-config` (`agent-session-settings-v1`): acpmux's
    /// `session/set_config_option`, which answers the agent's whole `configOptions`.
    public func setConfig(id configId: String, value: String) async throws -> Data {
        try await setting("agent-session-set-config", ["config_id": configId, "value": value])
    }

    /// The attached session's effective context inventory, from its own machine.
    public func context() async throws -> Data {
        try await context(["op": "get"])
    }

    /// Saves or resets a cmux-added context override on that machine. A project scope uses
    /// the attached session's directory; nil resets the saved override.
    public func setContextOverride(scope: String, text: String?, partId: String? = nil) async throws -> Data {
        var params: [String: any Sendable] = ["op": "set", "scope": scope]
        if let text { params["text"] = text }
        if let partId { params["partId"] = partId }
        return try await context(params)
    }

    private func context(_ params: [String: any Sendable]) async throws -> Data {
        _ = try await liveTransport()
        guard served.context else {
            throw AgentSessionAttachError(code: "agent_session.context_unsupported",
                                          message: "Update cmux on that machine to view or edit this chat's context.")
        }
        return try await call("agent-session-context", params)
    }

    private func setting(_ cmd: String, _ params: [String: any Sendable]) async throws -> Data {
        _ = try await liveTransport()
        guard served.settings else {
            throw AgentSessionAttachError(code: Self.settingsUnsupported,
                                          message: "update cmux on that machine to change this chat's model, mode or options from here")
        }
        return try await call(cmd, params)
    }

    /// Whether the daemon relays a Cloud chat's own sign-in (`agent-session-login-v1`).
    public func servesLogin() async -> Bool {
        (try? await liveConnection())?.1.login ?? false
    }

    /// How long a chat start may wait for its machine: the daemon there waits on acpmux as long as acpmux
    /// still answers, up to 15 minutes (`START_PATIENCE`, agent_session_start.rs), and answers
    /// `agent_session.timeout` itself when acpmux goes silent; this is that ceiling plus the carrier. A
    /// link that drops fails the start at once, as before. Was the client's 75 s, which a harness starting in
    /// a big folder on a busy machine passed (cmux#40385's matrix).
    static let startTimeout: Duration = .seconds(16 * 60)

    /// How long each login step may wait, past the daemon's own wait for it: start waits for the
    /// CLI's sign-in page (30 s), saving a key for its CLI (75 s), and finish for the person's
    /// approval in the browser (Codex, 15 min).
    static let loginFinishTimeout: Duration = .seconds(15 * 60)
    static func loginTimeout(_ op: String) -> Duration? {
        switch op {
        case "finish": loginFinishTimeout
        case "start": Duration.seconds(35)
        case "api_key": Duration.seconds(80)
        default: nil
        }
    }

    /// `agent-session-login` (`agent-session-login-v1`): one step of the attached chat's agent's own
    /// sign-in on that machine, as acpmux's `_acpmux/agent_login/<op>` on the tab's own session.
    /// acpmux's refusal is an answer (`{refused: {reason}}`); a daemon without the verb answers
    /// `unsupported`, so the card is not offered.
    public func login(_ op: String, _ fields: [String: String]) async throws -> Data {
        _ = try await liveTransport()
        guard served.login else { return Data(#"{"refused":{"reason":"unsupported"}}"#.utf8) }
        var params: [String: any Sendable] = ["op": op]
        for (key, value) in fields { params[key] = value }
        return try await call("agent-session-login", params,
                              timeout: Self.loginTimeout(op) ?? requestTimeout)
    }

    /// `agent-session-login` for a new chat with no session yet (`agent-session-login-machine-v1`,
    /// hq#11225): one step of its agent's sign-in on that machine itself (acpmux's
    /// `_acpmux/agent_login/<op>` with no session), on this client's surface, an unbound tab of that
    /// machine's store. The daemon there gates it as a start: `ownerLink` as for
    /// ``start(cwd:harness:homeConfirmed:personKey:ownerLink:model:startMode:)``, and the step goes
    /// with `vm_kind: "owner"` over the connection the owner answer was read for. A daemon without
    /// the capability answers `unsupported`, so the card says to sign in on that machine instead.
    public func machineLogin(_ op: String, _ fields: [String: String], ownerLink: OwnerLink? = nil) async throws -> Data {
        let unsupported = Data(#"{"refused":{"reason":"unsupported"}}"#.utf8)
        guard mode == .attach else { return unsupported }
        let (transport, served, callerOwnsVM) = try await ownedConnection(ownerLink) { _ in }
        guard served.loginMachine else { return unsupported }
        var params: [String: any Sendable] = ["op": op]
        for (key, value) in fields { params[key] = value }
        if callerOwnsVM { params["vm_kind"] = "owner" }
        guard !transport.isClosed else {
            throw AgentSessionAttachError(code: "agent_session.closed", message: "the connection ended before the sign-in step was sent")
        }
        return try await call("agent-session-login", params, timeout: Self.loginTimeout(op) ?? requestTimeout, on: transport)
    }

    public static func isClaudeSignedIn(endpoint: @escaping EndpointProvider, ownerLink: @escaping OwnerLink) async -> Bool {
        await isAgentSignedIn("claude", endpoint: endpoint, ownerLink: ownerLink)
    }

    public static func isAgentSignedIn(_ agent: String, endpoint: @escaping EndpointProvider, ownerLink: @escaping OwnerLink) async -> Bool {
        let client = AgentSessionAttachClient(surface: 0, endpoint: endpoint)
        let data = try? await client.settingsClaudeLogin("status", ["agent": agent], ownerLink: ownerLink)
        await client.close()
        guard let data, let reply = try? JSONDecoder().decode(JSONValue.self, from: data) else { return false }
        return reply["signedIn"]?.boolValue == true
    }

    /// A Claude Code sign-in step on the owner machine selected by Settings.
    public func settingsClaudeLogin(_ op: String, _ fields: [String: String], ownerLink: @escaping OwnerLink) async throws -> Data {
        let (transport, served, callerOwnsVM) = try await ownedConnection(ownerLink) { _ in }
        guard callerOwnsVM, served.loginSettings else {
            return Data(#"{"refused":{"reason":"unsupported"}}"#.utf8)
        }
        var params: [String: any Sendable] = ["op": op, "vm_kind": "owner"]
        if let session = fields["recoverySession"] {
            params["op"] = "recover_" + op
            params["recovery_session"] = session
        }
        for key in ["agent", "loginId", "code"] {
            if let value = fields[key] { params[key == "loginId" ? "login_id" : key] = value }
        }
        if op == "start", fields["reauthenticate"] == "true" { params["reauthenticate"] = true }
        return try await call("agent-session-login-settings", params,
                              timeout: Self.loginTimeout(op) ?? requestTimeout, on: transport)
    }

    /// The code ``btw(_:)`` throws for a daemon without `agent-session-btw-v1`.
    public static let btwUnsupported = "agent_session.btw_unsupported"

    /// `agent-session-btw` (`agent-session-btw-v1`): the composer's `/btw <question>`, as acpmux's
    /// inline `_acpmux/btw` on the tab's own session: `{text}`, or `{refused: {reason}}`. acpmux
    /// gives it 110 seconds.
    public func btw(_ question: String) async throws -> Data {
        guard mode == .attach else {
            throw AgentSessionAttachError(code: Self.btwUnsupported, message: "a read-only agent session asks no side question")
        }
        _ = try await liveTransport()
        guard served.btw else {
            throw AgentSessionAttachError(code: Self.btwUnsupported, message: "Update cmux on that machine to ask a side question here.")
        }
        return try await call("agent-session-btw", ["question": question], timeout: .seconds(125))
    }

    /// Reads one image from the attached session's host acpmux (`agent-session-media`).
    public func media(path: String) async throws -> Data {
        _ = try await liveTransport()
        return try await call("agent-session-media", ["path": path])
    }

    /// Reads one byte range of a video of the attached session's host (`agent-session-media` with
    /// an `offset`): `{offset, size, identity, data, mimeType?, handle?}`, base64 bytes. `handle`,
    /// from the previous answer, reads the same open file; nil opens it again.
    public func mediaRange(path: String, offset: Int, length: Int, handle: String?) async throws -> Data {
        _ = try await liveTransport()
        var params: [String: any Sendable] = ["path": path, "offset": offset, "length": length]
        if let handle { params["handle"] = handle }
        return try await call("agent-session-media", params)
    }

    /// Sends one Cloud repository action over this chat's authenticated daemon attachment.
    /// Repository actions are cmux-tui frame commands, so they share this connection rather
    /// than going through acpmux's JSON-RPC socket.
    public func cloudRepository(method: String, params: [String: any Sendable], timeout: Duration? = nil) async throws -> Data {
        guard Self.cloudRepositoryMethods.contains(method) else {
            throw AgentSessionAttachError(code: "cloud_repo.unsupported", message: "unsupported Cloud repository action")
        }
        return try await call(method, params, timeout: timeout)
    }

    private static let cloudRepositoryMethods: Set<String> = [
        "cloud.repo.sync", "cloud.repo.list", "cloud.repo.add", "cloud.repo.attached", "cloud.repo.wait_github",
    ]

    /// Ends the attachment and the connection; no push after it.
    public func close() {
        closed = true
        handler.set(nil)
        connecting?.cancel()
        connecting = nil
        transport?.close()
        transport = nil
    }

    // MARK: Private

    private func page(_ after: UInt64?, _ before: UInt64?, _ limit: Int?, _ kinds: [String]?,
                      maxBytes: Int?) -> [String: any Sendable] {
        var params: [String: any Sendable] = [:]
        if let after { params["after_seq"] = after }
        if let before { params["before_seq"] = before }
        if let limit { params["limit"] = limit }
        if let kinds { params["kinds"] = kinds }
        if let maxBytes, maxBytes > 0 { params["max_bytes"] = maxBytes }
        return params
    }

    /// One verb on the tab; the result's `data` as JSON, or the daemon's refusal. Each of `json`
    /// (a question's answers and annotations, as JSON) goes in the request as it is.
    /// `on`: that connection only (no reconnect), else the live one.
    private func call(_ cmd: String, _ params: [String: any Sendable], json: [String: Data?] = [:],
                      timeout: Duration? = nil, on pinned: LineTransport? = nil) async throws -> Data {
        let transport: LineTransport
        if let pinned { transport = pinned } else { transport = try await liveTransport() }
        var object: [String: Any] = params
        for case let (key, data?) in json {
            object[key] = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        }
        object["cmd"] = cmd
        object["surface"] = surface
        // Integers stay integers (the daemon reads u64 seqs and surface ids).
        let fields = try JSONSerialization.data(withJSONObject: object)
        let response: LineTransport.Response
        do {
            response = try await transport.request(cmd: cmd, timeout: timeout ?? requestTimeout) { id in
                Data(#"{"id":\#(id),"#.utf8) + fields.dropFirst()
            }
        } catch DaemonError.command(_, let message, let code, let details, _) {
            throw AgentSessionAttachError(code: code ?? "agent_session.refused", message: message, details: details)
        }
        return Self.data(of: response.line)
    }

    private func liveTransport() async throws -> LineTransport {
        try await liveConnection().0
    }

    /// The live connection and what its daemon serves. With ``reconnect``, a connection that fails
    /// (its endpoint, its socket or its handshake) asks it and is tried once more. The wait runs in
    /// the caller's task, so a cancelled call stops waiting, and nothing is sent after it. A failed
    /// first try ends no attachment: its loss is told only when no retry follows or it fails too.
    private func liveConnection() async throws -> (LineTransport, Served) {
        guard let reconnect else { return try await sharedConnection(quiet: false) }
        do {
            let connection = try await Self.retrying({ last in try await self.sharedConnection(quiet: !last) }, reconnect: reconnect)
            quietLoss = false
            return connection
        } catch {
            // The quiet first try's lost connection, unless the retry's own close told it.
            if quietLoss, let current = handler.take() {
                current("agent-session-closed", Data(#"{"event":"agent-session-closed","reason":"connection_lost"}"#.utf8))
            }
            quietLoss = false
            throw error
        }
    }

    /// `body(false)`, which asks `reconnect` when it throws, and runs `body(true)` (the last try)
    /// when that answers true. A cancelled call reconnects nothing and is not retried; a failure
    /// that is not the link's, or a link that does not come back, throws as it did.
    public static func retrying<T: Sendable>(_ body: @Sendable (_ last: Bool) async throws -> T, reconnect: Reconnect) async throws -> T {
        do {
            return try await body(false)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard !Task.isCancelled, await reconnect() else { throw error }
            try Task.checkCancellation()
            return try await body(true)
        }
    }

    /// The connection one try opens, shared with a try already running. `quiet`: its close before
    /// its handshake finished ends no attachment (``quietLoss`` remembers it).
    private func sharedConnection(quiet: Bool) async throws -> (LineTransport, Served) {
        if closed { throw AgentSessionAttachError(code: "agent_session.closed", message: "closed") }
        if let transport, !transport.isClosed { return (transport, served) }
        transport = nil
        if let connecting { return try await connecting.value }
        let task = Task { try await self.connect(quiet: quiet) }
        connecting = task
        defer { connecting = nil }
        let (transport, served) = try await task.value
        if closed {
            transport.close()
            throw AgentSessionAttachError(code: "agent_session.closed", message: "closed")
        }
        self.transport = transport
        self.served = served
        return (transport, served)
    }

    private func connect(quiet: Bool) async throws -> (LineTransport, Served) {
        connectsBegun += 1
        let number = connectsBegun
        let transport: LineTransport
        do {
            let endpoint = try await self.endpoint()
            transport = try LineTransport(path: endpoint.socketPath)
        } catch {
            if quiet { quietLoss = true }
            throw error
        }
        let handler = handler
        let surface = surface
        // A quiet try's close tells the attachment only once its handshake finished.
        let tells = OSAllocatedUnfairLock(initialState: !quiet)
        transport.start(
            onEvent: { name, line, _ in
                guard name.hasPrefix("agent-session-"), Self.surface(of: line) == surface else { return }
                handler.current?(name, line)
                if name == "agent-session-closed" { handler.set(nil) }
            },
            onClose: { [logger] reason in
                guard tells.withLock({ $0 }), let current = handler.current else { return }
                handler.set(nil)
                logger.info("agent attach connection ended: \(String(describing: reason), privacy: .public)")
                current("agent-session-closed", Data(#"{"event":"agent-session-closed","reason":"connection_lost"}"#.utf8))
            })
        let served: Served
        do {
            let identity = try await DaemonConnection.perform(IdentifyRequest(), on: transport, timeout: requestTimeout)
            guard identity.supports(mode.capability) else {
                transport.close()
                throw AgentSessionAttachError(code: "agent_session.unsupported", message: mode.unsupportedMessage)
            }
            served = Served(start: identity.supports(DaemonCapability.agentSessionStart.rawValue),
                            startNoCwd: identity.supports(DaemonCapability.agentSessionStartNoCwd.rawValue),
                            trust: identity.supports(DaemonCapability.agentSessionTrust.rawValue),
                            keyedReason: identity.supports(DaemonCapability.agentSessionStartKeyedReason.rawValue),
                            vmKind: identity.supports(DaemonCapability.agentSessionStartVMKind.rawValue),
                            model: identity.supports(DaemonCapability.agentSessionStartModel.rawValue),
                            permissionMode: identity.supports(DaemonCapability.agentSessionStartPermissionMode.rawValue),
                            startMode: identity.supports(DaemonCapability.agentSessionStartMode.rawValue),
                            credentials: identity.supports(Self.startCredentialsCapability),
                            codexCredentials: identity.supports(Self.startCodexCredentialsCapability),
                            endpointCredentials: identity.supports(Self.startEndpointCredentialsCapability),
                            subscriptionCredentials: identity.supports(Self.startSubscriptionCredentialsCapability),
                            credentialReattach: identity.supports(Self.credentialReattachCapability),
                            boundCredentials: identity.supports(Self.boundCredentialsCapability),
                            credentialWithdrawal: identity.supports(Self.credentialWithdrawalCapability),
                            claudeMachineLogin: identity.supports(Self.startClaudeMachineLoginCapability),
                            claudeTeamRoute: identity.supports(Self.startClaudeTeamRouteCapability),
                            trustVMKind: identity.supports(DaemonCapability.agentSessionTrustVMKind.rawValue),
                            prewarmTrust: identity.supports(Self.prewarmTrustCapability),
                            children: identity.supports(DaemonCapability.agentSessionChildren.rawValue),
                            fork: identity.supports(DaemonCapability.agentSessionFork.rawValue),
                            forkLive: identity.supports(DaemonCapability.agentSessionForkLive.rawValue),
                            side: identity.supports(DaemonCapability.agentSessionSide.rawValue),
                            presence: identity.supports(DaemonCapability.agentSessionPresence.rawValue),
                            attention: identity.supports(DaemonCapability.agentSessionAttention.rawValue),
                            folders: identity.supports(DaemonCapability.agentSessionFolders.rawValue),
                            settings: identity.supports(DaemonCapability.agentSessionSettings.rawValue),
                            login: identity.supports(DaemonCapability.agentSessionLogin.rawValue),
                            loginMachine: identity.supports(DaemonCapability.agentSessionLoginMachine.rawValue),
                            loginSettings: identity.supports(DaemonCapability.agentSessionLoginSettings.rawValue),
                            content: identity.supports(DaemonCapability.agentSessionContent.rawValue),
                            context: identity.supports(DaemonCapability.agentSessionContext.rawValue),
                            steer: identity.supports(DaemonCapability.agentSessionSteer.rawValue),
                            queueDecision: identity.supports(DaemonCapability.agentSessionQueueDecision.rawValue),
                            btw: identity.supports(DaemonCapability.agentSessionBtw.rawValue),
                            pageBytes: identity.supports(DaemonCapability.agentSessionPageBytes.rawValue),
                            hostCall: mode == .attach && identity.supports(DaemonCapability.agentSessionHostCall.rawValue))
            _ = try await DaemonConnection.perform(
                // `agent-session-presence-v1` echoed: the daemon then streams presence (an app
                // from before it would end its attachment on an event it does not know).
                // A teammate's team machine names the member by its signed id and shows this name.
                SetClientInfoRequest(name: mode.clientInfoName, kind: mode.clientInfoKind,
                                     capabilities: (served.presence ? [DaemonCapability.agentSessionPresence.rawValue] : [])
                                        // The daemon then sends an agent's calls on this chat to this app (cmux#66086).
                                        + (served.hostCall ? [DaemonCapability.agentSessionHostCall.rawValue] : []),
                                     personName: identity.supports(DaemonCapability.agentSessionMember.rawValue) ? personName : nil),
                on: transport, timeout: requestTimeout)
        } catch {
            if quiet { quietLoss = true }
            transport.close()
            throw error
        }
        tells.withLock { $0 = true }
        newest = (ObjectIdentifier(transport), number, tells)
        return (transport, served)
    }

    private static func surface(of line: Data) -> UInt64? {
        ((try? JSONSerialization.jsonObject(with: line)) as? [String: Any])?["surface"].flatMap { ($0 as? NSNumber)?.uint64Value }
    }

    /// The `data` member of an `ok:true` response line, as JSON.
    static func data(of line: Data) -> Data {
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let data = object["data"], JSONSerialization.isValidJSONObject(data),
              let encoded = try? JSONSerialization.data(withJSONObject: data) else { return Data("{}".utf8) }
        return encoded
    }
}

/// A refused attach verb: the daemon's `error_code` (`agent_session.*`) and text.
public struct AgentSessionAttachError: Error, Sendable, Equatable {
    public var code: String
    public var message: String
    /// A typed refusal's facts (the response's `data`), when it has them.
    public var details: JSONValue? = nil

    public init(code: String, message: String, details: JSONValue? = nil) {
        self.code = code
        self.message = message
        self.details = details
    }

    /// `agent_session.needs_keyed_start`: whether that machine's daemon says a keyed restart of
    /// its acpmux loses nothing (`safe_to_restart`); nil for any other refusal.
    public var keyedRestartSafe: Bool? {
        guard code == Self.needsKeyedStart else { return nil }
        return details?["safe_to_restart"]?.boolValue ?? false
    }

    public static let needsKeyedStart = "agent_session.needs_keyed_start"
    /// The refusal of a start on a teammate's Cloud machine (the card's New Cloud Machine, startRefusal.ts).
    public static let teamMachine = "agent_session.team_vm_blocked"

    /// The code the card sees: an owner check's refusal (`host_unverified`) on a machine its link
    /// says is a teammate's is that teammate refusal; every other code is as it came.
    public static func classified(_ code: String, teammate: Bool) -> String {
        code == "agent_session.host_unverified" && teammate ? teamMachine : code
    }
}

/// The current push handler, read on the transport's reader thread.
///
/// The closure lives inside a non-generic struct rather than directly as the lock's generic `Value`
/// so `withLock` never performs an `inout` reabstraction writeback that wraps the stored closure in
/// two more thunks on every read (#40144).
final class HandlerBox: Sendable {
    private struct State {
        var handler: AgentSessionAttachClient.EventHandler?
    }

    private let lock = Mutex(State())
    var current: AgentSessionAttachClient.EventHandler? { lock.withLock { $0.handler } }
    func set(_ handler: AgentSessionAttachClient.EventHandler?) { lock.withLock { $0.handler = handler } }
    /// The handler, which is cleared: one caller tells it the attachment ended.
    func take() -> AgentSessionAttachClient.EventHandler? {
        lock.withLock { state in
            defer { state.handler = nil }
            return state.handler
        }
    }
}
