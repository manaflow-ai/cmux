public import CmuxNextAgentPane
import CmuxNextBridge
public import CmuxNextDaemon
public import Foundation

/// A new chat's start on another machine, as the remote pane host calls it.
public nonisolated struct AgentTabRemoteStart {
    public nonisolated init() {}
    public static let registryPrefix = "registry:"
    /// Each request of the start's client but the start (`AgentSessionAttachClient.startTimeout`).
    public static let timeout: Duration = .seconds(75)

    public struct Started: Sendable, Equatable {
        public let surface: UInt64
        public let session: String
        /// The machine's own phases of the start (`timings_ms`), when its daemon sent them.
        public var phases: [String: Int]?

        public init(surface: UInt64, session: String, phases: [String: Int]? = nil) {
            self.surface = surface
            self.session = session
            self.phases = phases
        }
    }
}

/// The pane host of an agent chat tab whose session runs on another machine: the tab's own
/// session daemon (the remote store that lists it, `agent-session-attach-v1`) carries the chat.
/// Each connection of the page gets a fresh daemon attachment (``RemoteAcpmuxWire`` over
/// ``AgentSessionAttachClient``); the page never reaches that machine's acpmux directly.
public nonisolated struct AgentTabRemoteHost: AgentPaneHostProviding {
    /// Live daemon capability snapshot read at each handshake so a host created while its Cloud machine
    /// was paused picks up the live daemon's capabilities and registry host once the machine wakes.
    public struct LiveCapabilities: Sendable {
        public var known: Bool
        public var trust: Bool
        public var login: Bool
        public var side: Bool
        public var fork: Bool
        public var ownerCloud: Bool
        public var linksHost: String?
        public var tabHost: String?

        public init(known: Bool, trust: Bool, login: Bool, side: Bool, fork: Bool, ownerCloud: Bool, linksHost: String?, tabHost: String? = nil) {
            self.known = known
            self.trust = trust
            self.login = login
            self.side = side
            self.fork = fork
            self.ownerCloud = ownerCloud
            self.linksHost = linksHost
            self.tabHost = tabHost
        }
    }

    public let surface: UInt64
    /// The chat's session; nil for a new chat that ``start`` starts on its machine first.
    public let session: String?
    public let machine: String
    public let hostID: String
    /// The daemon's store host (`registry:<id>`), which opening a
    /// remote child checks its lineage under; the wire notes the daemon's links under it too.
    public var linksHost: String?
    public let endpoint: AgentSessionAttachClient.EndpointProvider
    /// Asked when a connection to the machine fails: reconnects a down link and tries once more
    /// (``AgentPaneMachineLink/reconnecting(machine:)``); nil, never.
    public var reconnect: AgentSessionAttachClient.Reconnect?
    /// `.observe` opens the remote session as a read-only viewer with no mutation fallback.
    public var mode: AgentSessionAttachClient.Mode = .attach
    /// Present only for a Cloud VM resolved by the native machine registry, with the signed-in person's name a teammate's machine shows.
    public var cloudMachineID: String?
    public var personName: String?
    public var savedChat: (@Sendable (String) async -> Data?)? // a Cloud chat's tail from cmux Cloud's own copy (``CloudSavedChat``), for a cold open that kept none (peerSnapshot)
    public var cloudAccount: [String?]?
    /// The App opens this Cloud chat's hand-off turns (``CloudHandoffTurnOpener``).
    public var cloudHandoffs = false
    /// The prompt rows of session `session` with a turn checkpoint (``AgentPaneHandshake/cloudTurnRewind``);
    /// nil unless `cloud.turnCheckpoints` is on for this signed-in Cloud chat.
    public var cloudTurnRewind: (@MainActor @Sendable (_ session: String) async -> [String])?
    /// Sources offers Add Folder (``AgentPaneHandshake/cloudFolderAdd``, ``CloudUploads/addFolder(tab:session:services:)``).
    public var cloudFolderAdd = false
    /// The machine's daemon answers the folder trust question (`agent-session-trust-v1`).
    public var servesTrust = false
    /// The machine's daemon says whether a keyed acpmux restart loses nothing
    /// (`agent-session-start-keyed-reason-v1`, cx-0w0jj).
    public var servesKeyedReason = false
    /// The machine's daemon relays a chat's own sign-in (`agent-session-login-v1`) and opens its side
    /// chats there (`agent-session-side-v1`): a new chat's page offers Sign in and New side chat.
    public var servesLogin = false
    public var servesSide = false
    /// The machine's daemon forks a chat through a turn there (`agent-session-fork-v1`): a new chat's page offers Fork.
    public var servesFork = false
    public var knownCapabilities = false
    /// A new chat signs its agent in there before it has a session (`agent-session-login-machine-v1`).
    public var servesMachineLogin = false
    /// After Claude Code signs in from a chat, retire the Mac's legacy model connections.
    public var claudeSignedIn: (@Sendable () async -> Void)?
    /// A Cloud machine's link owner answer (``CloudMachineLinks/ownerLink``), read at each trust call
    /// and never kept. Nil for a machine that is not a Cloud machine.
    public var ownerLink: AgentSessionAttachClient.OwnerLink?
    /// Redelivers a tracked Copilot grant when this chat reattaches to its guest daemon (never wakes when `allowReconnect` is false).
    public var restoreCloudCredential: (@Sendable (UInt64, String, Bool) async -> Bool)?
    /// Brings the machine's daemon to this app's build now and answers whether an update turn ran
    /// (``DaemonUpdatePolicy/updateNow(_:)``); nil where the app cannot.
    public var updateMachine: (@Sendable () async -> Bool)?
    /// The chat runs on the person's own Cloud VM (``RemoteAcpmuxWire/ownerCloud(_:served:)``).
    public var ownerCloud: RemoteAcpmuxWire.OwnerCloud?
    /// A new Cloud chat's steps to its first token on the composer send's timeline (``CloudSendTimelines``, cmux#45953).
    public var cloudSendMark: (@Sendable (_ step: String, _ phases: [String: Int]?) -> Void)?
    public var chatNoted: RemoteAcpmuxWire.ChatNoted?
    public var hostCall: RemoteAcpmuxWire.HostCall?
    public static func notesChats(of machine: String) -> RemoteAcpmuxWire.ChatNoted {
        { AgentTurnStateStore.shared.noteRemote($0, host: $1, machine: machine) }
    }

    /// The keyed restart of the machine's acpmux (an SSH machine, or a paired server on the ssh
    /// route); nil where the app has no exec channel of its own (cx-0q7o).
    public var approvals: AgentPaneRemoteApprovals?
    /// Reads the daemon's live capabilities at handshake time; nil keeps the values captured at init.
    public var readCapabilities: (@Sendable () async -> LiveCapabilities)?
    /// Whether the remote daemon has loaded its live tab tree; false while a paused Cloud machine has not
    /// connected yet so `existing()` returning nil keeps the saved-copy handshake open instead of throwing `unknown_tab`.
    public var liveTreeLoaded: (@Sendable () async -> Bool)?
    /// The tab this app opened on that machine as the store lists it: its surface there, and its
    /// session once its first send started one. Never starts one.
    public var existing: (@Sendable () async throws -> (surface: UInt64, session: String?)?)?
    /// Starts a new chat in the machine's own acpmux (`agent-session-start`, policy `ask`) in the
    /// page's folder with the page's agent (nil: the tab's own) and answers the tab's surface there
    /// and the session (``AgentTabStore/startRemoteChat``). Called only by the page's first send.
    public var start: (@Sendable (_ cwd: String?, _ harness: String?, _ model: String?, _ personKey: AgentSessionAttachClient.PersonKey?) async throws
        -> AgentTabRemoteStart.Started)?

    public init(
        surface: UInt64,
        session: String?,
        machine: String,
        hostID: String,
        endpoint: @escaping AgentSessionAttachClient.EndpointProvider,
        reconnect: AgentSessionAttachClient.Reconnect? = nil,
        servesTrust: Bool = false,
        servesKeyedReason: Bool = false,
        approvals: AgentPaneRemoteApprovals? = nil
    ) {
        self.surface = surface
        self.session = session
        self.machine = machine
        self.hostID = hostID
        self.endpoint = endpoint
        self.reconnect = reconnect
        self.servesTrust = servesTrust
        self.servesKeyedReason = servesKeyedReason
        self.approvals = approvals
    }

    public func cloudRepository(method: String, params: [String: any Sendable], timeout: Duration?) async throws -> Data {
        try await AgentSessionAttachClient.forwardingCloudRepository(surface: surface, reconnect: reconnect, endpoint: endpoint, method: method, params: params, timeout: timeout)
    }

    public func peerSnapshot(sessionId: String) async -> Data? { await savedChat?(sessionId) }

    public func handshake(sessionId: String?) async throws -> AgentPaneHandshake {
        var surface = surface
        var session = sessionId ?? self.session
        // The tab this run opened may have been provisional when this host was made: the store's
        // surface and the session come from the tab (also on a reconnect after the first send).
        if let existing {
            if let found = try await existing() {
                (surface, session) = (found.surface, found.session ?? session)
            } else if session != nil, await (liveTreeLoaded?() ?? true) {
                // A known chat whose tab the store does not list: never attach through a surface
                // the store has not confirmed (the provisional one this host was made with).
                throw AgentRemoteStartRefusal(code: "agent_session.unknown_tab", machine: machine)
            }
        }
        let live = await readCapabilities?()
        let effectiveKnown = live?.known ?? knownCapabilities
        let effectiveTrust = live?.trust ?? servesTrust
        let effectiveLogin = live?.login ?? servesLogin
        let effectiveSide = live?.side ?? servesSide
        let effectiveFork = live?.fork ?? servesFork
        let effectiveLinksHost = live?.linksHost ?? linksHost
        let fallbackHost = cloudMachineID.map { hostID == AgentTabRemoteStart.registryPrefix + $0 } ?? false
        let effectiveHostID = live?.tabHost ?? (fallbackHost ? effectiveLinksHost : nil) ?? hostID
        let effectiveOwnerCloud = live.map { RemoteAcpmuxWire.ownerCloud(ownerLink, served: $0.ownerCloud) } ?? ownerCloud
        let machineSignIn = if cloudMachineID == nil { true } else { await ownerLink?() != nil }
        let route: AgentPaneRemoteRoute
        // The folder trust question of this machine (cx-1bhjj) and a new chat's sign-in there before it
        // has a session (hq#11225), each on the tab as its store lists it.
        let tab: AgentTabRemoteClient.TabSurface = { [existing, surface] in try await existing?()?.surface ?? surface }
        let ask = AgentTabRemoteClient.trust(tab: tab, reconnect: reconnect, endpoint: endpoint, ownerLink: ownerLink)
        let machineLogin = AgentTabRemoteClient.machineLogin(tab: tab, reconnect: reconnect, endpoint: endpoint, ownerLink: ownerLink)
        if let session {
            let gate = mode == .attach ? restoreCloudCredential.map { restore in CloudCredentialPromptGate { [existing, surface, session] allowReconnect in
                let currentSurface: UInt64
                if let existing {
                    guard let liveSurface = try? await existing()?.surface, liveSurface != 0 else { return false }
                    currentSurface = liveSurface
                } else {
                    guard surface != 0 else { return false }
                    currentSurface = surface
                }
                return await restore(currentSurface, session, allowReconnect)
            } } : nil
            let resolveSurface: (@Sendable () async throws -> UInt64?)?
            if let existing {
                resolveSurface = { @Sendable [existing, liveTreeLoaded, machine] in
                    if let found = try await existing() { return found.surface }
                    if await (liveTreeLoaded?() ?? true) {
                        throw AgentSessionAttachError(code: "agent_session.unknown_tab", message: "No chat tab on \(machine)")
                    }
                    return nil
                }
            } else {
                resolveSurface = nil
            }
            route = AgentPaneRemoteRoute(machine: machine, hostID: effectiveHostID, approvals: approvals) { [surface, session, endpoint, reconnect, personName, chatNoted, machineSignIn, effectiveKnown, effectiveTrust, effectiveLogin, effectiveSide, effectiveFork, effectiveHostID, effectiveLinksHost, effectiveOwnerCloud, resolveSurface] in
                let client = AgentSessionAttachClient(surface: surface, mode: mode, reconnect: reconnect, personName: personName, resolveSurface: resolveSurface, endpoint: endpoint)
                let cloudRepository = AgentSessionAttachClient.forwardingCloudRepository(surface: surface, reconnect: reconnect, endpoint: endpoint)
                return RemoteAcpmuxWire(client: AgentTabRemoteClient(client: client, mode: mode), session: session, host: effectiveHostID, linksAlias: effectiveLinksHost, trust: mode == .attach && effectiveTrust ? ask : nil, ownerCloud: mode == .attach ? effectiveOwnerCloud : nil, cloudRepository: cloudRepository, servesLogin: mode == .attach && effectiveLogin, servesSide: mode == .attach && effectiveSide, servesFork: mode == .attach && effectiveFork, knownCapabilities: effectiveKnown, machineSignIn: machineSignIn, claudeSignedIn: claudeSignedIn, chatNoted: mode == .attach ? chatNoted : nil, chatOwned: ownerLink.map { link -> RemoteAcpmuxWire.ChatOwned in { @Sendable in await link() != nil } }, hostCall: mode == .attach ? hostCall : nil, beforePrompt: gate.map { gate in { @Sendable in await gate.waitBeforePrompt() } })
            }
        } else if let start, mode == .attach {
            // A new chat: nothing runs on that machine until the page's first send (cx-k21v). The
            // page shows the New Tab page or an empty chat; its `session/new` starts the chat.
            route = AgentPaneRemoteRoute(machine: machine, hostID: effectiveHostID, approvals: approvals) { [endpoint, reconnect, personName, chatNoted, effectiveTrust, effectiveLogin, effectiveSide, effectiveFork, effectiveHostID, effectiveLinksHost, effectiveOwnerCloud] in
                RemoteAcpmuxWire(start: { [approvals = approvals, servesKeyedReason, updateMachine, cloudSendMark, restartsInStart = cloudMachineID == nil] cwd, harness, model in
                    let started: AgentTabRemoteStart.Started
                    do {
                        started = try await AgentRemoteStartCoordinator(approvals: approvals, servesKeyedReason: servesKeyedReason,
                                                                  updateMachine: updateMachine, restartsInStart: restartsInStart)
                            .keyedStart(cwd, harness, model, proceed: Self.proceedAlways, start: start)
                    } catch let refusal as AgentRemoteStartRefusal {
                        throw AgentSessionRemoteError(code: refusal.code, message: effectiveTrust ? refusal.userMessage : refusal.withoutTrust.userMessage, folder: refusal.folder, facts: refusal.pageFacts)
                    }
                    cloudSendMark?("start", started.phases)
                    let client = AgentSessionAttachClient(surface: started.surface, reconnect: reconnect, personName: personName, endpoint: endpoint)
                    return (AgentTabRemoteClient(client: client, mode: .attach), started.session, started.surface)
                }, host: effectiveHostID, linksAlias: effectiveLinksHost, trust: effectiveTrust ? ask : nil, ownerCloud: effectiveOwnerCloud, cloudRepositoryStart: AgentSessionAttachClient.forwardingStartedCloudRepository(reconnect: reconnect, endpoint: endpoint),
                servesLogin: effectiveLogin, servesSide: effectiveSide, servesFork: effectiveFork, machineSignIn: machineSignIn, machineLogin: servesMachineLogin ? machineLogin : nil, claudeSignedIn: claudeSignedIn, milestone: cloudSendMark.map { mark -> RemoteAcpmuxWire.Milestone in { step in mark(step, nil) } }, chatNoted: chatNoted, chatOwned: ownerLink.map { link -> RemoteAcpmuxWire.ChatOwned in { @Sendable in await link() != nil } }, hostCall: hostCall)
            }
        } else {
            throw AgentRemoteStartRefusal.startUnsupported(machine: machine)
        }
        var handshake = AgentPaneHandshake.acpmux(.remote(route), sessionId: session)
        // The chat exists on its machine: never a fallback to another one.
        if session != nil { handshake.sessionMustExist = true }
        // The composer's machine chip names the chat's machine, not this Mac (cx-k21v).
        handshake.machineName = machine
        (handshake.cloudMachineID, handshake.cloudAccount) = (cloudMachineID, cloudAccount)
        handshake.cloudRepositoryAvailable = cloudMachineID != nil
        if cloudHandoffs { handshake.cloudHandoffs = true }
        if cloudFolderAdd, cloudMachineID != nil { handshake.cloudFolderAdd = true }
        if cloudMachineID != nil, let session, let rows = cloudTurnRewind { handshake.cloudTurnRewind = await rows(session) }
        return handshake
    }

    /// A start with no step to check first (the page's own first send). A named function, not a
    /// default `{}`: an async closure default argument can overrun its context (cx-bsue).
    @Sendable public static func proceedAlways() async throws {}

    /// Starts the new chat now, as the page's first send would (`cmux cloud start-session`): the
    /// same keyed start, in `cwd` (nil: the tab's seed folder, then its workspace's) with `harness`.
    /// `proceed` runs before each step that changes that machine (a keyed restart, each start
    /// try): its throw stops the start there, and what it threw is what this throws.
    public func startNow(cwd: String?, harness: String, model: String? = nil, proceed: @escaping @Sendable () async throws -> Void) async throws -> AgentTabRemoteStart.Started {
        guard let start else { throw AgentRemoteStartRefusal.startUnsupported(machine: machine) }
        return try await AgentRemoteStartCoordinator(approvals: approvals, servesKeyedReason: servesKeyedReason, updateMachine: updateMachine, restartsInStart: cloudMachineID == nil)
            .keyedStart(cwd, harness, model, proceed: proceed, start: start)
    }

    /// A reconnect replaces a Cloud link's ticket and the daemon's endpoint provider. Resolve
    /// that provider for each connection attempt so a retry never retains the superseded ticket.
    @MainActor public static func endpoint(on daemon: DaemonService) -> AgentSessionAttachClient.EndpointProvider {
        { [weak daemon] in
            guard let provider = await daemon?.remoteEndpoint else { throw DaemonError.notConnected }
            return try await provider()
        }
    }

    /// Reads `daemon`'s live capabilities on the main actor for handshake-time capability refresh.
    @MainActor public static func liveCapabilities(of daemon: DaemonService, tabKey: String? = nil) -> @Sendable () async -> LiveCapabilities {
        { @MainActor [weak daemon] in
            guard let daemon else {
                return LiveCapabilities(known: false, trust: false, login: false, side: false, fork: false, ownerCloud: false, linksHost: nil, tabHost: nil)
            }
            let registryID = daemon.store.registryID ?? daemon.identity?.sessionID
            let linksHost = (!daemon.isLocal && registryID?.isEmpty == false) ? registryID.map { AgentTabRemoteStart.registryPrefix + $0.lowercased() } : nil
            let tabHost = tabKey.flatMap { daemon.store.tab(id: $0)?.agentSession?.host }
            return LiveCapabilities(
                known: daemon.connection != nil && daemon.identity != nil,
                trust: daemon.supports(DaemonCapability.agentSessionTrust.rawValue),
                login: daemon.supports(DaemonCapability.agentSessionLogin.rawValue),
                side: daemon.supports(DaemonCapability.agentSessionSide.rawValue),
                fork: daemon.supports(DaemonCapability.agentSessionFork.rawValue),
                ownerCloud: daemon.supports(RemoteAcpmuxWire.ownerCloudCapability),
                linksHost: linksHost,
                tabHost: tabHost
            )
        }
    }
}
