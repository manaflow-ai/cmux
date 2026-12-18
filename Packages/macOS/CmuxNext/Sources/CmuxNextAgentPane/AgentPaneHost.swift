public import CmuxNextDesign
public import Foundation
import CmuxNextCompat
import os

/// Produces the handshake for a pane. The App picks the live acpmux host or
/// the mock; the pane never knows which.
public nonisolated protocol AgentPaneHostProviding: Sendable {
    func handshake(sessionId: String?) async throws -> AgentPaneHandshake
    /// Reads this Mac's persisted peer tail without waiting for the page handshake.
    func peerSnapshot(sessionId: String) async -> Data?
    /// Starts the daemon before a page is visible. Callers may treat this as
    /// best effort because the normal page handshake still reports failures.
    func prewarm() async throws
    /// ``prewarm()`` at launch, for the chats the launch restores: a host may keep what it found
    /// for the first page handshake after it (``AcpmuxHost``, CMUX-571).
    func prewarmForRestoredChats() async throws
    /// The peers listed by the same daemon the composer Environment picker reads.
    func chatPeers() async throws -> [AgentChatPeer]
    /// The handshake for a page that lost its daemon. Starts one only after a
    /// crash, so a daemon the user stopped stays stopped.
    func reconnectHandshake(sessionId: String?) async throws -> AgentPaneHandshake
    /// The folder of the daemon's session `sessionId`, nil when it has none.
    /// Never starts a daemon.
    func sessionFolder(sessionId: String) async throws -> AgentPaneSessionFolder?
    /// Saves a file the person dropped into session `sessionId` on the machine that runs it (an
    /// ssh peer's chat: on that peer) and answers its path there. Throws
    /// ``AgentPaneFilePutFailure``. Never starts a daemon.
    func putFile(sessionId: String, name: String, data: Data) async throws -> String
    func putFile(sessionId: String, name: String, file: URL) async throws -> String
    /// A person asked to restart acpmux from this app's own binary after a refusal named another
    /// binary on the socket (``AgentPaneHostError/daemonRefused(holder:socketPath:reason:executable:owner:)``
    /// with an owner): stops that daemon, keeping its sessions, so the next handshake starts this
    /// app's. Only while `owner`, the binary the refusal named, still holds the socket. True when
    /// it stopped.
    func restartAcpmux(owner: AcpmuxSocketOwner) async -> Bool
    /// One event each time this host's own acpmux answers a lookup (any pane's, a restart's): a pane
    /// whose handshake loop stopped asks again then (AgentPaneView `observeAcpmuxAnswers`). Nil when
    /// this host has no daemon of its own.
    func acpmuxAnswers() -> AsyncStream<Void>?
    /// The person's click on a request this app's running acpmux lacks (it is older than the app):
    /// restarts this app's own daemon on the app's build, keeping its chats, and answers the socket of
    /// the new one. Nil when nothing restarted: no daemon of this host's own, an attached or Chief
    /// home daemon, or one whose chats would be lost.
    func restartOutdatedAcpmux(sessionId: String?) async -> String?
    /// The acpmux whose socket is `socket`, for an answer the host gives itself on the person's
    /// behalf (``AgentPaneAskAnswer``): nil when this host's daemon listens elsewhere, or it has none.
    func answerEnvironment(socket: String) async -> AcpmuxEnvironment?
    /// Sends a cmux-tui Cloud repository action on the owning daemon connection.
    func cloudRepository(method: String, params: [String: any Sendable], timeout: Duration?) async throws -> Data
}

extension AgentPaneHostProviding {
    /// Hosts without a daemon answer a reconnect like a first handshake.
    public func reconnectHandshake(sessionId: String?) async throws -> AgentPaneHandshake {
        try await handshake(sessionId: sessionId)
    }

    public func peerSnapshot(sessionId: String) async -> Data? { nil }

    public func prewarm() async throws {}

    /// Hosts that keep nothing for a handshake prewarm as at any other time.
    public func prewarmForRestoredChats() async throws { try await prewarm() }

    public func chatPeers() async throws -> [AgentChatPeer] { [] }

    /// Hosts without a daemon know no session folders.
    public func sessionFolder(sessionId: String) async throws -> AgentPaneSessionFolder? { nil }

    /// Hosts without a daemon have none to restart.
    public func restartAcpmux(owner: AcpmuxSocketOwner) async -> Bool { false }

    /// Hosts without a daemon have no answers to tell.
    public nonisolated func acpmuxAnswers() -> AsyncStream<Void>? { nil }

    /// Hosts without a daemon have none to restart.
    public func restartOutdatedAcpmux(sessionId: String?) async -> String? { nil }

    /// Hosts without a daemon answer nothing themselves.
    public func answerEnvironment(socket: String) async -> AcpmuxEnvironment? { nil }

    public func cloudRepository(method: String, params: [String: any Sendable], timeout: Duration?) async throws -> Data {
        throw AgentSessionRemoteError(code: "remote.unsupported", message: "Cloud repository actions are unavailable")
    }

    /// Hosts without a daemon take no files.
    public func putFile(sessionId: String, name: String, data: Data) async throws -> String {
        throw AgentPaneFilePutFailure.unsupported
    }

    public func putFile(sessionId: String, name: String, file: URL) async throws -> String {
        let data = try await Task.detached(priority: .utility) {
            try Data(contentsOf: file)
        }.value
        return try await putFile(sessionId: sessionId, name: name, data: data)
    }
}

/// A host's own refusal of a handshake, already in the user's language (a chat on another
/// machine that its machine refused to start); the pane says it as it is.
public nonisolated protocol AgentPaneHostRefusal: Error {
    var userMessage: String { get }
    /// The machine the refused chat belongs to, for the composer's machine chip (cx-k21v): a chat
    /// of another machine never shows this Mac's name, also while it is refused. Nil: unknown.
    var machineName: String? { get }
}

public extension AgentPaneHostRefusal {
    var machineName: String? { nil }
}

/// Why the live host could not produce a handshake.
public nonisolated enum AgentPaneHostError: Error, Equatable, Sendable {
    /// No `acpmux` executable in the app bundle, on `PATH`, or in the usual
    /// install directories.
    case acpmuxNotFound
    /// The daemon could not be started or reached; `cause` says why
    /// (``AcpmuxFailureCause``) and its log has the details.
    case daemonFailed(logPath: String, cause: AcpmuxFailureCause = .other)
    /// The daemon ran an old version that an update replaced; the app handed it
    /// off and its owner starts the bundled one. The page retries on its own.
    case daemonRestarting
    /// Nothing listens on the socket and this handshake may not start a
    /// daemon (``AgentPaneHostProviding/reconnectHandshake(sessionId:)``).
    case daemonStopped
    /// Nothing listens on the Chief home's socket: only the Chief host starts
    /// that daemon, never a tab (cx-ebm.54).
    case chiefStopped
    /// Nothing listens on the Chief home's socket yet, and its owner (the Chief host) was asked
    /// to start (#25570). The page retries on its own and connects once the host is up.
    case chiefStarting
    /// A daemon answers on `socketPath`, but this build may not use it: it runs another
    /// executable (`holder`, the cmux app that owns it, when known) or failed the peer check
    /// for `reason`. Its log says nothing, since the daemon itself never saw a failure.
    /// `executable` is this app's own acpmux: the message's shutdown command runs it. `owner`:
    /// the binary that holds the socket, when this app may stop it and start its own
    /// (``AgentPaneHostProviding/restartAcpmux(owner:)``); nil when it may not.
    case daemonRefused(holder: String?, socketPath: String, reason: String, executable: String = "acpmux",
                       owner: AcpmuxSocketOwner? = nil)
    case timedOut
}

/// Finds the running acpmux daemon, or starts one, and hands the page its
/// WebSocket endpoint. Concurrent handshakes (several panes opening at once)
/// share one lookup, so they never race to spawn two daemons. A reconnect
/// only looks; it never starts a daemon.
public actor AcpmuxHost: AgentPaneHostProviding {
    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "agent-pane.acpmux")
    private let resolveEnvironment: @Sendable () -> AcpmuxEnvironment?
    /// Whether the daemon gets the session offer tools now (`AcpmuxEnvironment.offersSessionTools`:
    /// ``AgentPaneSuggestedTasks/forNextDaemon``: `sessions.promptSuggestions` or the forcing tunable), read at each
    /// daemon start: a change applies to the next daemon this app starts, never to the one running.
    private let offersSessionTools: @Sendable () -> Bool
    /// Whether the daemon keeps the agent message runaway guard on now (`AcpmuxEnvironment.agentPairGuard`,
    /// the `agent.pairGuard` Debug Settings toggle), read at each daemon start like the offer tools.
    private let agentPairGuard: @Sendable () -> Bool
    /// The guard's cap and window in seconds now (`agent.pairCap`, `agent.pairWindow`), read with it.
    private let agentPairCap: @Sendable () -> (messages: Int, windowSeconds: Int)
    /// Kept only once found, so acpmux installed after the first chat is picked up.
    private var environment: AcpmuxEnvironment?
    /// The lookup in flight, by whether it may start a daemon.
    private var inFlight: [Bool: Task<AcpmuxWebEndpoint, any Error>] = [:]
    /// When each lookup in ``inFlight`` is overdue (its ``lookupBound`` plus ``lookupGrace``): no
    /// caller waits past it, and the host drops a lookup still running then, so the next caller
    /// starts a fresh one.
    private var inFlightOverdue: [Bool: ContinuousClock.Instant] = [:]
    /// The whole lookup's deadline (``lookupDeadline``) and its grace (``lookupGrace``); tests shorten them.
    private let lookupBound: Duration
    private let lookupOverdueGrace: Duration
    /// The prewarm's finished lookup, kept for the next handshake (CMUX-571): a restored chat's page
    /// asked a second after the prewarm found the daemon, and paid the whole lookup again before its
    /// chat could draw. One handshake takes it, only while fresh (``AcpmuxPrewarmedEndpoint``); a
    /// restart drops it, and a page whose connect fails asks again with a full lookup.
    private var prewarmed = AcpmuxPrewarmedEndpoint()
    /// The last lookup's settling (``lookupSettled()``).
    private var settling: Task<Void, Never>?
    /// Runs one lookup; nil: ``findOrStart(_:daemons:startsDaemon:owned:heal:startOwner:approver:adoption:deadline:)``
    /// (a recorder in tests).
    private let lookup: (@Sendable (AcpmuxEnvironment, Bool) async throws -> AcpmuxWebEndpoint)?
    /// False for a daemon this app does not own (the Chief home's, which the
    /// Chief host starts): every handshake then only looks, as a reconnect
    /// does. It never stops, hands off or starts that daemon, so a subagent
    /// tab never ends the Chief's acpmux under its host (cx-ebm.54).
    private let startsDaemons: Bool
    /// Heals a daemon this app does not own that runs a replaced bundle: its
    /// owner hands it off and starts the bundled one (the Chief host,
    /// `ChiefAcpmuxHeal`). Returns whether it did. Nil: this host cannot heal.
    private let healReplaced: (@Sendable () async -> Bool)?
    /// Asks the owner of a daemon this app does not start (the Chief host, `ChiefBrainKeeper`)
    /// to start when nothing listens on its socket. Returns whether a start is on its way: then
    /// the handshake fails as ``AgentPaneHostError/chiefStarting`` and the page retries, instead
    /// of waiting for someone to open Home (#25570). Nil: nobody to ask.
    private let startOwner: (@Sendable () async -> Bool)?
    /// The app's local daemons (``AcpmuxLocalDaemons``): its marks say restarting in Settings while
    /// a handoff runs; it keeps two Restart acpmux from stopping two daemons.
    private let daemons: AcpmuxLocalDaemons
    /// Stops this app's own daemon for ``restartOutdatedAcpmux(sessionId:)``; one per host.
    private let daemonStop = AcpmuxDaemonStop(); nonisolated let tcpSocketScans = AcpmuxServerPeer.TCPSocketScanCache()
    /// Gets this Mac's approver key to each daemon this host connects (``AgentPanePeerApprover``); nil: none.
    private let peerApprover: AgentPanePeerApprover?
    /// Whether a lookup waits for this launch's build-home adoption (``AcpmuxAdoptionGate``; a stand-in in tests).
    private let adoption: AcpmuxAdoptionGate

    /// - Parameters:
    ///   - daemons: the app's one ``AcpmuxLocalDaemons``, shared by every host.
    ///   - healReplaced: called once per daemon pid when a daemon this
    ///     host does not start (`startsDaemons: false`) runs from a replaced bundle.
    ///   - startOwner: called when nothing listens on the socket of a daemon this host does not
    ///     start: asks its owner to start it; true when a start is on its way.
    ///   - peerApprover: the app's approver key, given to each daemon this host connects.
    public init(daemons: AcpmuxLocalDaemons, environment: AcpmuxEnvironment?, startsDaemons: Bool = true,
                healReplaced: (@Sendable () async -> Bool)? = nil,
                startOwner: (@Sendable () async -> Bool)? = nil, peerApprover: AgentPanePeerApprover? = nil) {
        self.resolveEnvironment = { environment }
        // The setting, as the resolving initializer reads it: an environment never carries it.
        self.offersSessionTools = { AgentPaneSuggestedTasks.forNextDaemon.isOn }
        self.agentPairGuard = { environment?.agentPairGuard ?? true }
        self.agentPairCap = { (environment?.agentPairCap ?? 20, environment?.agentPairWindowSeconds ?? 600) }
        self.startsDaemons = startsDaemons
        self.healReplaced = healReplaced
        self.startOwner = startOwner
        self.daemons = daemons
        self.peerApprover = peerApprover
        self.adoption = .live
        self.lookup = nil
        self.lookupBound = Self.lookupDeadline
        self.lookupOverdueGrace = Self.lookupGrace
    }

    /// Looks for acpmux (bundled, PATH, install directories) on the actor,
    /// off the main thread, at the first handshake that needs it. `daemons`: the app's one
    /// ``AcpmuxLocalDaemons``, shared by every host. Computer Use needs nothing from the app:
    /// acpmux asks the cmux-tui daemon for the Computer Use worker's endpoint.
    public init(daemons: AcpmuxLocalDaemons, resolve: @escaping @Sendable () -> AcpmuxEnvironment?,
                offersSessionTools: @escaping @Sendable () -> Bool = { AgentPaneSuggestedTasks.forNextDaemon.isOn },
                agentPairGuard: @escaping @Sendable () -> Bool = { AgentPaneTunables.agentPairGuard.value },
                agentPairCap: @escaping @Sendable () -> (messages: Int, windowSeconds: Int) = {
                    (Int(AgentPaneTunables.agentPairCap.value), Int(AgentPaneTunables.agentPairWindow.value))
                },
                peerApprover: AgentPanePeerApprover? = nil) {
        self.init(daemons: daemons, resolve: resolve, offersSessionTools: offersSessionTools,
                  agentPairGuard: agentPairGuard, agentPairCap: agentPairCap, peerApprover: peerApprover,
                  lookup: nil, adoption: .live)
    }

    /// `lookup` runs one lookup with the environment and whether it may start a daemon (a recorder
    /// in tests; nil: the real lookup); `adoption` says when a lookup waits for the build-home
    /// adoption (a stand-in in tests).
    init(daemons: AcpmuxLocalDaemons, resolve: @escaping @Sendable () -> AcpmuxEnvironment?,
         offersSessionTools: @escaping @Sendable () -> Bool = { AgentPaneSuggestedTasks.forNextDaemon.isOn },
         agentPairGuard: @escaping @Sendable () -> Bool = { AgentPaneTunables.agentPairGuard.value },
         agentPairCap: @escaping @Sendable () -> (messages: Int, windowSeconds: Int) = {
             (Int(AgentPaneTunables.agentPairCap.value), Int(AgentPaneTunables.agentPairWindow.value))
         },
         peerApprover: AgentPanePeerApprover? = nil,
         lookup: (@Sendable (AcpmuxEnvironment, Bool) async throws -> AcpmuxWebEndpoint)? = nil,
         adoption: AcpmuxAdoptionGate = .live, lookupDeadline: Duration = AcpmuxHost.lookupDeadline,
         lookupGrace: Duration = AcpmuxHost.lookupGrace) {
        self.resolveEnvironment = resolve
        self.offersSessionTools = offersSessionTools
        self.agentPairGuard = agentPairGuard
        self.agentPairCap = agentPairCap
        self.startsDaemons = true
        self.healReplaced = nil
        self.startOwner = nil
        self.daemons = daemons
        self.peerApprover = peerApprover
        self.lookup = lookup
        self.adoption = adoption
        self.lookupBound = lookupDeadline
        self.lookupOverdueGrace = lookupGrace
    }

    public func handshake(sessionId: String?) async throws -> AgentPaneHandshake {
        if let kept = prewarmed.take(at: .now) { return .acpmux(connection(kept), sessionId: sessionId) }
        // A handshake that looks up itself (it joins a launch prewarm still running, or asks again to
        // recover the person's proof) leaves nothing for a later one: that one looks up in full.
        prewarmed.drop()
        return .acpmux(connection(try await endpoint(startsDaemon: true)), sessionId: sessionId)
    }

    public func reconnectHandshake(sessionId: String?) async throws -> AgentPaneHandshake {
        prewarmed.drop()
        return .acpmux(connection(try await endpoint(startsDaemon: false)), sessionId: sessionId)
    }

    /// The host socket's connection, with this daemon launch's LocalApp token read now, on the
    /// actor (it changes at every launch, so it is read at every handshake and reconnect).
    private func connection(_ endpoint: AcpmuxWebEndpoint) -> AcpmuxConnection {
        AcpmuxConnection(endpoint: endpoint, home: environment?.home, socketPath: environment?.socketPath,
                         executable: environment?.executable)
    }

    public func prewarm() async throws {
        _ = try await endpoint(startsDaemon: true)
    }

    /// The local socket for native callers. Joins the pane's in-flight startup and returns once its daemon is ready.
    public func readyEnvironment() async throws -> AcpmuxEnvironment {
        _ = try await endpoint(startsDaemon: true)
        guard let environment else { throw AgentPaneHostError.acpmuxNotFound }
        return environment
    }

    /// The launch's prewarm keeps its endpoint for the restored chat's first handshake, unless a
    /// restart or another handshake came while it looked (``AcpmuxPrewarmedEndpoint``).
    public func prewarmForRestoredChats() async throws {
        let generation = prewarmed.generation
        let found = try await endpoint(startsDaemon: true)
        prewarmed.keep(found, at: .now, unlessDroppedSince: generation)
    }

    /// Waits until the last lookup has left `inFlight` (tests: the next call starts its own lookup).
    func lookupSettled() async { await settling?.value }

    public func chatPeers() async throws -> [AgentChatPeer] {
        // Validate the app's daemon/home just as a composer handshake does. Listing never
        // starts another daemon; the tab store already prewarms its own host.
        // Waits for the lookup like a pane; a picker shows that the other Macs are not loaded yet
        // while it waits (AgentChatDestinations.updates), and the caller's cancel ends this wait.
        // One deadline covers the lookup's wait and the peers read: a daemon that never answers
        // ends as the picker's "could not list" row (reopening it asks again), never a picker
        // waiting forever. It is the lookup's own bound, so a loaded daemon is waited out (#28083).
        let deadline = ContinuousClock.now + lookupBound
        _ = try await endpoint(startsDaemon: false, until: deadline)
        guard let environment else { throw AgentPaneHostError.acpmuxNotFound }
        let left = deadline - .now
        guard left > .zero else { throw AgentPaneHostError.timedOut }
        do {
            return try await AcpmuxStatusClient.chatPeers(socketPath: environment.socketPath, deadline: left)
        } catch is AgentPaneDeadlineExceeded {
            throw AgentPaneHostError.timedOut
        }
    }

    public func peerSnapshot(sessionId: String) async -> Data? {
        if environment == nil { environment = resolveEnvironment() }
        guard let environment,
              let reply = try? await AcpmuxStatusClient.call(
                socketPath: environment.socketPath, method: "_acpmux/peer_snapshot",
                params: ["sessionId": sessionId, "limit": 400, "maxBytes": 256 * 1024],
                deadline: .milliseconds(200)) else { return nil }
        return try? JSONSerialization.data(withJSONObject: reply)
    }

    public func sessionFolder(sessionId: String) async throws -> AgentPaneSessionFolder? {
        if environment == nil { environment = resolveEnvironment() }
        guard let environment else { throw AgentPaneHostError.acpmuxNotFound }
        return try await AcpmuxStatusClient.sessionFolder(socketPath: environment.socketPath, sessionId: sessionId)
    }

    public func putFile(sessionId: String, name: String, data: Data) async throws -> String {
        if environment == nil { environment = resolveEnvironment() }
        guard let environment else { throw AgentPaneFilePutFailure.unsupported }
        return try await AcpmuxStatusClient.putFile(socketPath: environment.socketPath, sessionId: sessionId, name: name, data: data)
    }

    public func putFile(sessionId: String, name: String, file: URL) async throws -> String {
        if environment == nil { environment = resolveEnvironment() }
        guard let environment else { throw AgentPaneFilePutFailure.unsupported }
        return try await AcpmuxStatusClient.putFile(socketPath: environment.socketPath, sessionId: sessionId, name: name, file: file)
    }

    /// Only a host that starts daemons restarts one: never the Chief home's (cx-ebm.54).
    public func restartAcpmux(owner: AcpmuxSocketOwner) async -> Bool {
        guard startsDaemons else { return false }
        if environment == nil { environment = resolveEnvironment() }
        guard let environment, !environment.isAttached, owner.socketPath == environment.socketPath else { return false }
        prewarmed.drop()
        daemons.noteStoppedByPerson(home: environment.home)
        return await AcpmuxSocketOwner.takeOver(environment: environment, owner: owner, daemons: daemons)
    }

    public nonisolated func acpmuxAnswers() -> AsyncStream<Void>? {
        daemons.answers()
    }

    /// Restarts this app's own daemon after a request it lacked, then starts the bundled one (a
    /// lookup that may start daemons). Only a daemon that keeps its chats across the restart (agent
    /// hosts or chats on disk, as an update's handoff), never an attached one or the Chief home's.
    public func restartOutdatedAcpmux(sessionId: String?) async -> String? {
        guard startsDaemons else { return nil }
        if environment == nil { environment = resolveEnvironment() }
        guard let environment, !environment.isAttached,
              let status = try? await AcpmuxStatusClient.status(socketPath: environment.socketPath),
              AcpmuxVersionHandoff.keepsItsChats(agentHosts: status.agentHosts, chatsOnDisk: status.chatsOnDisk),
              let daemon = await daemonStop.daemon(environment), daemons.claimStop(daemon.pid) else { return nil }
        let pid = daemon.pid
        prewarmed.drop()
        Self.logger.info("acpmux \(pid, privacy: .public) lacks a request the app made; restarting it on the app's build")
        daemons.noteStoppedByPerson(home: environment.home)
        // Gone already (it exited on its own meanwhile) counts as stopped: the bundled one starts below.
        let stopped = daemonStop.terminate(daemon) ? await AgentPaneProcessExit(pid: pid).event(within: .seconds(15)) : !agentPaneProcessIsRunning(pid)
        daemons.endStop(pid)
        guard stopped else { return nil }
        // A lookup another pane started before the stop waits on the old daemon and fails with it:
        // let it settle, then look up again, which starts the bundled daemon.
        if let old = inFlight[true] {
            _ = await old.result
            settled(old, startsDaemon: true)
        }
        guard (try? await endpoint(startsDaemon: true)) != nil else { return nil }
        return environment.socketPath
    }

    /// The install check's canary (``AcpmuxInstallCanary``) against this host's own daemon, started
    /// on this build when none runs (an older one is handed off to it). Nil when this host starts no
    /// daemon or its daemon is attached (another app's).
    public func installCanary() async -> AcpmuxInstallCanary.Outcome? {
        guard startsDaemons else { return nil }
        if environment == nil { environment = resolveEnvironment() }
        guard let environment, !environment.isAttached else { return nil }
        guard (try? await endpoint(startsDaemon: true)) != nil else { return .inconclusive("the agent service did not start") }
        // The lookup can hand back an older build's daemon: one whose handoff request failed, that
        // did not exit within the handoff's wait, or whose socket this launch already handed off
        // once (AcpmuxVersionHandoff.handOffIfStale returns false and the lookup serves it). Its
        // answer says nothing about this build.
        if let bundled = await AcpmuxVersionHandoff.bundledBuild(environment) {
            let running = (try? await Self.lookupStatus(socketPath: environment.socketPath))?.build
            if running != bundled { return .inconclusive("the agent service runs build \(running ?? "?"), not \(bundled)") }
        }
        return await AcpmuxInstallCanary.run(socketPath: environment.socketPath)
    }

    /// This host's own daemon, only when `socket` is its socket: the Chief home's host answers for
    /// the Chief home's chats, the app's for the app's.
    public func answerEnvironment(socket: String) async -> AcpmuxEnvironment? {
        if environment == nil { environment = resolveEnvironment() }
        guard let environment, environment.socketPath == socket else { return nil }
        return environment
    }

    /// The endpoint of this host's daemon, from the shared lookup. `callerDeadline`: this caller's
    /// own; it stops waiting then (``AgentPaneHostError/timedOut``) while the lookup goes on for the
    /// others. No caller waits past the lookup's own deadline plus ``lookupGrace``.
    private func endpoint(startsDaemon asked: Bool, until callerDeadline: ContinuousClock.Instant? = nil) async throws -> AcpmuxWebEndpoint {
        if environment == nil { environment = resolveEnvironment() }
        guard var environment else {
            // The chat's line says only that the service is missing; the folders searched are said here.
            Self.logger.error("acpmux environment unresolved startsDaemon=\(asked && startsDaemons, privacy: .public) searched=PATH,\(AcpmuxEnvironment.installDirectories.joined(separator: ","), privacy: .public)")
            throw AgentPaneHostError.acpmuxNotFound
        }
        // An attached daemon (`CMUX_NEXT_ACPMUX_ATTACH`) is another app's: only look, as the Chief's tabs do.
        let owned = startsDaemons && !environment.isAttached
        let startsDaemon = asked && owned
        // A lookup waits for a slow daemon's answer (``findOrStart(_:daemons:startsDaemon:owned:heal:startOwner:approver:adoption:deadline:)``):
        // every caller shares it, and each one may stop its own wait (its cancel) while the
        // lookup goes on for the others.
        if let task = inFlight[startsDaemon] { return try await join(task, startsDaemon: startsDaemon, until: callerDeadline) }
        // A reconnect during a start waits for that daemon instead of
        // reporting it stopped.
        if !startsDaemon, let task = inFlight[true] { return try await join(task, startsDaemon: true, until: callerDeadline) }
        environment.offersSessionTools = offersSessionTools()
        environment.agentPairGuard = agentPairGuard()
        (environment.agentPairCap, environment.agentPairWindowSeconds) = agentPairCap()
        Self.logger.info("acpmux environment resolved executable=\(environment.executable.path, privacy: .public) home=\(environment.home.path, privacy: .public) socket=\(environment.socketPath, privacy: .public) startsDaemon=\(startsDaemon, privacy: .public)")
        // task-owner: stored in inFlight and cleared when it settles; callers await its value
        var heal: (@Sendable (Int32) async -> Bool)?
        if let healReplaced {
            heal = { @Sendable (pid: Int32) async -> Bool in await self.healOnce(pid: pid, healReplaced) }
        }
        let (startOwner, approver, daemons, adoption) = (startOwner, peerApprover, daemons, adoption)
        let lookup = lookup
        // One deadline for the whole lookup, passed down to every status call in it (the launch
        // keeps its own stall bound, ``AcpmuxDaemonLauncher/launch(_:deadline:)``).
        let deadline = ContinuousClock.now + lookupBound
        let overdue = deadline + lookupOverdueGrace
        let task = Task {
            let endpoint = if let lookup { try await lookup(environment, startsDaemon) } else {
                try await Self.findOrStart(environment, daemons: daemons, startsDaemon: startsDaemon, owned: owned,
                                           heal: heal, startOwner: startOwner, approver: approver, adoption: adoption,
                                           deadline: deadline)
            }
            Self.markLookup("lookup_end", owned: owned)
            // A pane whose handshake loop stopped asks again now that acpmux answers (AgentPaneView
            // `observeAcpmuxAnswers`): the event that ends its terminal state, never a tick.
            daemons.noteAnswered()
            return endpoint
        }
        inFlight[startsDaemon] = task
        inFlightOverdue[startsDaemon] = overdue
        // The lookup leaves `inFlight` when it settles, not when this caller stops waiting: a
        // caller that cancels must not let the next one start a second lookup beside it. One still
        // running when it is overdue (a step that ignored its deadline) is cancelled and left, so
        // the next caller starts a fresh lookup instead of joining one that cannot end.
        // task-owner: one per lookup; ends when the lookup settles or is overdue
        settling = Task { [weak self] in
            let ended = await Self.ended(task, by: overdue)
            await self?.settled(task, startsDaemon: startsDaemon, overdue: !ended)
        }
        return try await join(task, startsDaemon: startsDaemon, until: callerDeadline)
    }

    /// Whether `task` ended (either way) by `instant`.
    private nonisolated static func ended(_ task: Task<AcpmuxWebEndpoint, any Error>, by instant: ContinuousClock.Instant) async -> Bool {
        do {
            _ = try await AcpmuxSharedWait.value(of: task, until: instant)
        } catch is AgentPaneDeadlineExceeded {
            return false
        } catch {}
        return true
    }

    /// One caller's wait for the shared lookup `task`: until the caller's own deadline or the
    /// lookup's overdue time, whichever comes first, then ``AgentPaneHostError/timedOut``.
    private func join(_ task: Task<AcpmuxWebEndpoint, any Error>, startsDaemon: Bool,
                      until callerDeadline: ContinuousClock.Instant?) async throws -> AcpmuxWebEndpoint {
        let overdue = inFlightOverdue[startsDaemon]
        let until = [callerDeadline, overdue].compactMap { $0 }.min()
        do {
            return try await AcpmuxSharedWait.value(of: task, until: until)
        } catch is AgentPaneDeadlineExceeded {
            Self.logger.error("acpmux lookup unanswered by this caller's deadline startsDaemon=\(startsDaemon, privacy: .public)")
            throw AgentPaneHostError.timedOut
        }
    }

    private func settled(_ task: Task<AcpmuxWebEndpoint, any Error>, startsDaemon: Bool, overdue: Bool = false) {
        guard inFlight[startsDaemon] == task else { return }
        if overdue {
            Self.logger.error("acpmux lookup still running past its deadline startsDaemon=\(startsDaemon, privacy: .public); dropped, the next caller looks up again")
            task.cancel()
        }
        inFlight[startsDaemon] = nil
        inFlightOverdue[startsDaemon] = nil
    }

    /// Whether the enroll after a launch may hand the daemon off. Only a daemon this launch
    /// started: a launch that lost the lock race got the winner's readiness (`lockHeld`), and the
    /// winner is another client's daemon, which a handoff would shut down under that client and
    /// leave this one holding a dead endpoint. Such a daemon is enrolled like the one the
    /// exited-before-ready branch finds (`mayHandOff: false`).
    static func mayHandOff(after launched: AcpmuxDaemonLauncher.Launched) -> Bool {
        launched.startedHere
    }

    /// The pane's endpoint from `_acpmux/status` read on a connection whose server peer is the
    /// acpmux this app runs (cx-fcaq review P3-1): a squatter on the unix socket cannot point the
    /// pane at another daemon's WebSocket. It waits for the answer as long as a loaded daemon
    /// takes (``findOrStart`` says why). Another cmux install's daemon (NIGHTLY shares
    /// `~/.acpmux` with older builds) is accepted under ``AcpmuxServerPeer``'s rules 1 and 2; it is never
    /// enrolled, so its allows stay refused. (The pane also checks the port's listener and the
    /// accepted end before its first frame.)
    /// `deadline`: the lookup's; past it ``AgentPaneHostError/timedOut``.
    private static func verifiedEndpoint(_ environment: AcpmuxEnvironment, until deadline: ContinuousClock.Instant) async throws -> AcpmuxWebEndpoint {
        let handoffEnds = ContinuousClock.now + .seconds(3)
        var delay: Duration = .milliseconds(100)
        // wakeup-allow: bounded retry while the daemon recreates its Unix socket; this exits at the deadline or on any non-transient refusal.
        while true {
            let left = deadline - .now
            guard left > .zero else { throw AgentPaneHostError.timedOut }
            do {
                let result = try await AcpmuxServerPeer.call(socketPath: environment.socketPath, method: "_acpmux/status",
                                                             params: [:], executable: environment.executable,
                                                             allowForeign: true, deadline: left)
                return try AcpmuxStatus(result).endpoint()
            } catch AcpmuxServerPeer.Refusal.timedOut {
                logger.error("acpmux endpoint status unanswered by the lookup's deadline socket=\(environment.socketPath, privacy: .public)")
                throw AgentPaneHostError.timedOut
            } catch let refusal as AcpmuxServerPeer.Refusal where refusal.isTransientRestart && ContinuousClock.now < handoffEnds {
                let remaining = handoffEnds - ContinuousClock.now
                // wakeup-allow: bounded backoff for the transient socket handoff; the deadline limits this sleep to three seconds.
                try await Task.sleep(for: min(delay, remaining))
                delay = min(delay * 2, .milliseconds(500))
            }
        }
    }

    /// The pane's error for a peer check that refused the daemon on `environment`'s socket,
    /// logged with who holds it, so "acpmux did not start" never hides a running daemon.
    /// `reason` replaces the refusal's own description (a replaced bundle names itself).
    /// `startsDaemons`: whether this host may replace the daemon (``restartAcpmux(owner:)``); the refusal
    /// then carries the binary on the socket as its owner, for Restart acpmux only.
    static func refused(_ refusal: AcpmuxServerPeer.Refusal, _ environment: AcpmuxEnvironment,
                        reason: String? = nil, startsDaemons: Bool = true) -> AgentPaneHostError {
        var holder: String?
        var refusedPath: String?
        if case .otherExecutable(let path) = refusal {
            holder = AcpmuxServerPeer.holderName(executablePath: path)
            refusedPath = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        }
        let found = AcpmuxSocketOwner.read(socketPath: environment.socketPath)
        // This app's own acpmux on the socket is never replaced by itself, and a refusal that named
        // a binary offers to replace only that one: a daemon that took the socket since is not it.
        let owner = found.flatMap { owner in
            owner.path == environment.executable.resolvingSymlinksInPath().path
                || refusedPath.map({ $0 != owner.path }) == true ? nil : owner
        }
        AcpmuxFailureLog(logPath: environment.logPath).record(.peerRefused, detail: "\(environment.socketPath): \(refusal.description)")
        logger.error("acpmux at \(environment.socketPath, privacy: .public) refused: \(refusal.description, privacy: .public); held by \(holder ?? "unknown", privacy: .public); this app runs \(environment.executable.path, privacy: .public)")
        return .daemonRefused(holder: holder, socketPath: environment.socketPath, reason: reason ?? refusal.description,
                              executable: environment.executable.path, owner: startsDaemons ? owner : nil)
    }

    /// Each stale daemon's heal, by pid: one heal per daemon, however many panes ask,
    /// and a later ask gets the same answer.
    private var heals: [Int32: Task<Bool, Never>] = [:]

    private func healOnce(pid: Int32, _ heal: @escaping @Sendable () async -> Bool) async -> Bool {
        if let running = heals[pid] { return await running.value }
        // task-owner: kept in `heals` for this actor's life; one per stale daemon pid
        let task = Task { await heal() }
        heals[pid] = task
        return await task.value
    }

    /// A shutdown removes `daemon.pid`; kill -9 or a crash leaves it naming a dead process,
    /// and a daemon nobody reaped leaves a zombie, which `kill(pid, 0)` still reports alive.
    private static func crashed(_ home: URL) -> Bool {
        guard let text = try? String(contentsOf: home.appendingPathComponent("daemon.pid"), encoding: .utf8),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 else { return false }
        return !agentPaneProcessIsRunning(pid)
    }

    /// Logs `cause` to the daemon's log and makes the error the pane shows.
    private static func failure(_ environment: AcpmuxEnvironment, _ cause: AcpmuxFailureCause, detail: String) -> AgentPaneHostError {
        AcpmuxFailureLog(logPath: environment.logPath).record(cause, detail: detail)
        return .daemonFailed(logPath: environment.logPath, cause: cause)
    }

    /// The refusal of a daemon of another acpmux home on this app's socket: it is another app's
    /// or tag's. Never hand it off, stop it, key it or use it.
    private static func foreignHome(_ status: AcpmuxStatus, _ environment: AcpmuxEnvironment) -> AgentPaneHostError {
        logger.error("acpmux socket=\(environment.socketPath, privacy: .public) serves home=\(status.home ?? "", privacy: .public), not this app's home=\(environment.home.path, privacy: .public)")
        AcpmuxFailureLog(logPath: environment.logPath).record(.foreignHome, detail: "home \(status.home ?? "?")")
        let holder = status.pid.flatMap(AcpmuxVersionHandoff.executablePath(pid:)).map(AcpmuxServerPeer.holderName(executablePath:))
        return .daemonRefused(holder: holder, socketPath: environment.socketPath,
                              reason: "\(AgentPaneHostError.foreignHomeReason)\(status.home ?? ""), not \(environment.home.path)",
                              executable: environment.executable.path)
    }

    /// How long each of the lookup's status calls waits before it asks again on a new connection;
    /// the last one waits for its answer until the lookup's deadline (``lookupDeadline``).
    static let lookupStatusAttempts: [Duration] = [.seconds(5), .seconds(10), .seconds(20)]

    /// The whole lookup's deadline, shared by every status call in it and by every caller that
    /// waits on it. A slow daemon is not a dead one (rule R5): this is long enough for one that is
    /// loaded (Austin, 2026-10-29, answers after seconds) and the same 150 s the app gives
    /// cmux-tui's restore (`DaemonLauncher.ensureRestoreCap`). Past it the lookup ends as
    /// ``AgentPaneHostError/timedOut``, which stops or starts nothing: the page asks again with a
    /// fresh lookup, and its waiting line offers Restart agent service meanwhile (hostRetry.ts).
    /// Before it, a status call made just before the daemon restarted waited on a connection
    /// nothing would answer, and every pane waited on it with no end (no-hangs, 2026-11-24).
    public static let lookupDeadline: Duration = .seconds(150)
    /// How long past ``lookupDeadline`` the host waits for a lookup whose step ignored it before it
    /// drops that lookup, so no caller joins one that cannot end.
    static let lookupGrace: Duration = .seconds(5)

    /// The lookup's `_acpmux/status`. A call that hears nothing in a few seconds is asked again on
    /// a new connection: one made just before the daemon restarted waited on a socket nothing would
    /// answer, and the pane said "Waiting for the agent service" for minutes after the new daemon
    /// was up (Leo, 2026-11-06). A late answer still decides nothing (#28083, rule R5): a call
    /// that missed its time is only asked again, never read as a daemon to stop or start, and the
    /// last call waits as long as the daemon takes.
    /// `deadline`: the lookup's; the last call waits until it, then ``AgentPaneDeadlineExceeded``.
    /// `unanswered`: run once, when the first call heard nothing (``standWaiter(_:adoption:)``).
    static func lookupStatus(socketPath: String, attempts: [Duration] = lookupStatusAttempts,
                             until deadline: ContinuousClock.Instant = .now + lookupDeadline,
                             unanswered: (@Sendable () -> Void)? = nil) async throws -> AcpmuxStatus {
        var unanswered = unanswered
        for attempt in attempts {
            let left = deadline - .now
            guard left > .zero else { break }
            do {
                return try await AcpmuxStatusClient.status(socketPath: socketPath, deadline: min(attempt, left))
            } catch is AgentPaneDeadlineExceeded {
                try Task.checkCancellation()
                logger.info("acpmux status unanswered after \(attempt.components.seconds, privacy: .public)s; asking again")
                unanswered?()
                unanswered = nil
            }
        }
        let left = deadline - .now
        guard left > .zero else { throw AgentPaneDeadlineExceeded(label: "acpmux _acpmux/status") }
        return try await AcpmuxStatusClient.status(socketPath: socketPath, deadline: left)
    }

    /// A daemon that holds its lock and socket and answers nothing (hung, or stopped) is acpmux's
    /// own to judge, not this app's (rule R5: no timer here decides). So a lookup whose first
    /// status call heard nothing starts the daemon the ordinary way: that start loses the lock and
    /// stands as the home's one waiter, which replaces the holder only when its own probes fail
    /// and the holder's progress beat is stale past acpmux's bound (`daemon/hung_holder.rs`); a
    /// slow daemon that still beats is never touched, and a second start behind a standing waiter
    /// exits at once. Before this nothing started that waiter, so a hung daemon of the app's own
    /// kept every chat disconnected until the person restarted it (cmux#69364). The lookup's own
    /// calls go on: the replaced holder's exit closes them, and the pane's next ask finds the new one.
    private nonisolated static func standWaiter(_ environment: AcpmuxEnvironment, adoption: AcpmuxAdoptionGate) {
        logger.info("acpmux status unanswered: starting a waiter for socket=\(environment.socketPath, privacy: .public)")
        // task-owner: ends at the waiter's ready line, at its exit, or after the launch's stall time with no log write
        Task.detached(priority: .utility) {
            do {
                let launched = try await AcpmuxDaemonLauncher.launchReporting(environment, adoption: adoption)
                logger.info("acpmux waiter ended: a daemon answers startedHere=\(launched.startedHere, privacy: .public)")
            } catch {
                logger.info("acpmux waiter ended: \(String(describing: error), privacy: .public)")
            }
        }
    }

    /// `_acpmux/status` of a daemon that just started, or won the start: waits up to 3 s while
    /// its socket is still being bound, as ``verifiedEndpoint(_:until:)`` does, then for its answer
    /// until the lookup's `deadline`. Nil when none answers.
    private static func startedStatus(_ environment: AcpmuxEnvironment, until deadline: ContinuousClock.Instant) async -> AcpmuxStatus? {
        let bindEnds = ContinuousClock.now + .seconds(3)
        var delay: Duration = .milliseconds(100)
        // wakeup-allow: bounded retry while the started daemon binds its Unix socket; this exits at the deadline or on any other failure.
        while true {
            let left = deadline - .now
            guard left > .zero else {
                logger.error("acpmux status after a start unanswered by the lookup's deadline")
                return nil
            }
            do {
                return try await AcpmuxStatusClient.status(socketPath: environment.socketPath, deadline: left)
            } catch AcpmuxStatusClient.Failure.unreachable where ContinuousClock.now < bindEnds {
                // wakeup-allow: bounded backoff for the socket bind; the deadline limits this sleep to three seconds.
                do { try await Task.sleep(for: min(delay, bindEnds - ContinuousClock.now)) } catch { return nil }
                delay = min(delay * 2, .milliseconds(500))
            } catch {
                logger.error("acpmux status after a start failed error=\(String(describing: error), privacy: .public)")
                return nil
            }
        }
    }

    /// Finds this home's daemon, or starts one when none runs. A daemon is started again only
    /// when its process is gone: nothing listens on the socket and `daemon.pid` names no running
    /// process (``crashed(_:)``), or a handoff stopped it. A daemon that is slow to answer is not
    /// a dead one (rule R5: no timer decides correctness): under load (Austin, 2026-10-29, about
    /// 80 agents, load 150 to 252) acpmux answered after the 2 s status deadline, and stopping it
    /// then made every chat reload and the load worse. So the status calls here wait for the
    /// answer until the lookup's `deadline` (``lookupDeadline``), and a daemon that exits closes
    /// the connection, which ends the wait sooner; the pane shows that it is connecting meanwhile,
    /// and every pane that asks shares this one lookup. Past the deadline the lookup ends as
    /// ``AgentPaneHostError/timedOut``, stopping or starting nothing; the next ask looks up again.
    /// - Parameters:
    ///   - daemons: where a handoff or takeover marks the home restarting (Settings' daemon line).
    ///   - approver: gets this Mac's approver key to the daemon found or started; nil: none.
    /// A launch mark of the acpmux lookup (``AgentPaneLaunchTimings``): `acpmux.<name>` for the
    /// app's own daemon, `acpmux.other.<name>` for one it does not start (a Chief home's).
    private nonisolated static func markLookup(_ name: String, owned: Bool) {
        AgentPaneLaunchTimings.shared.mark(owned ? "acpmux.\(name)" : "acpmux.other.\(name)")
    }

    private static func findOrStart(_ environment: AcpmuxEnvironment, daemons: AcpmuxLocalDaemons, startsDaemon: Bool, owned: Bool,
                                    heal: (@Sendable (Int32) async -> Bool)?,
                                    startOwner: (@Sendable () async -> Bool)? = nil,
                                    approver: AgentPanePeerApprover? = nil,
                                    adoption: AcpmuxAdoptionGate = .live,
                                    deadline: ContinuousClock.Instant) async throws -> AcpmuxWebEndpoint {
        Self.markLookup("lookup_start", owned: owned)
        // cmux NEXT adopts its old acpmux home before it asks or starts a daemon (cx-is1kf.9): the
        // adoption stops a daemon of a home it moves. A home it no longer changes (every relaunch
        // after the first) is looked up at once while it ends in the background; one it may still
        // change waits a bounded time, then the pane retries (``AcpmuxAdoptionGate``).
        guard await adoption.lookupMayProceed(home: environment.home) else {
            logger.info("acpmux lookup waits for the build-home adoption home=\(environment.home.path, privacy: .public)")
            Self.markLookup("adoption_pending", owned: owned)
            throw AgentPaneHostError.daemonRestarting
        }
        Self.markLookup("adopted", owned: owned)
        // This lookup took a stray daemon over or handed a stale one off: Settings' daemon line
        // says restarting until it ends.
        var handedOff = false
        defer { if handedOff { daemons.mark(home: environment.home, restarting: false) } }
        do {
            let waiter: (@Sendable () -> Void)? = owned && !environment.isAttached
                ? { @Sendable in Self.standWaiter(environment, adoption: adoption) } : nil
            let status = try await Self.lookupStatus(socketPath: environment.socketPath, until: deadline, unanswered: waiter)
            Self.markLookup("status_answered", owned: owned)
            // A daemon of another acpmux home answers on this socket: it is another app's or
            // tag's. Never hand it off, stop it or use it.
            guard status.serves(home: environment.home) else { throw Self.foreignHome(status, environment) }
            // After an update the daemon may be the previous build's: hand it
            // off (its agents keep running under their hosts) and start ours.
            // A reconnect never stops or starts a daemon. It still gives a daemon that restarted
            // this launch's person key (a signed daemon takes it by this app's signature), so
            // the reconnected pane's allows keep working.
            guard startsDaemon else {
                // An attached daemon keeps its owner's person key.
                if !environment.isAttached {
                    _ = await AcpmuxPersonKey.enroll(status, environment: environment, mayHandOff: false)
                    approver?.register(environment)
                }
                // A daemon that only runs an old version an update replaced: its owner
                // hands it off (its agents are adopted) and starts the bundled one. One that
                // stays (the handoff failed) still serves its chats: the peer check takes it as
                // another install's, so the pane shows them instead of a refusal.
                let replaced = status.pid.map(AcpmuxVersionHandoff.replaced(pid:)) == true
                if replaced, let pid = status.pid {
                    logger.info("acpmux \(pid) runs a replaced bundle's executable")
                    if let heal, await heal(pid) {
                        logger.info("acpmux \(pid) ran a replaced bundle; its owner restarts it")
                        throw AgentPaneHostError.daemonRestarting
                    }
                }
                do {
                    return try await Self.verifiedEndpoint(environment, until: deadline)
                } catch let refusal as AcpmuxServerPeer.Refusal {
                    // Only a refusal is a failure to reach acpmux; a replaced daemon that serves its chats is not.
                    if replaced, let pid = status.pid {
                        AcpmuxFailureLog(logPath: environment.logPath).record(.replacedBundle, detail: "pid \(pid): \(refusal)")
                    }
                    let reason = replaced ? AcpmuxFailureCause.replacedBundle.logText : nil
                    throw Self.refused(refusal, environment, reason: reason, startsDaemons: owned)
                }
            }
            // After an update, or for this launch's person key (`AcpmuxPersonKey`): a daemon
            // that cannot take the key is handed off and ours starts with it. A daemon no cmux
            // install runs (`~/.local/bin/acpmux`) is taken over first (`AcpmuxStrayDaemon`).
            let stray = await AcpmuxStrayDaemon.handOffIfStray(status, environment: environment, daemons: daemons)
            let stale = stray ? true : await AcpmuxVersionHandoff.handOffIfStale(status, environment: environment, daemons: daemons)
            handedOff = stale
            if stale { Self.markLookup("handed_off", owned: owned) }
            let stopped = stale ? true : await AcpmuxPersonKey.enroll(status, environment: environment, daemons: daemons)
            guard stopped else {
                approver?.register(environment)
                return try await Self.verifiedEndpoint(environment, until: deadline)
            }
        } catch AcpmuxStatusClient.Failure.unreachable {
            logger.info("acpmux status unreachable socket=\(environment.socketPath, privacy: .public) startsDaemon=\(startsDaemon, privacy: .public)")
            // Nothing listens on the socket: start a daemon below. A reconnect of the app's own
            // home starts one too, after a crash (cx-6bgzj) and after a clean stop alike: a
            // relaunch after an update finds the old daemon shut down (its pid file removed, so
            // not a crash) and this launch holds no mark of who stopped it, which left every
            // restored chat on a stopped line until someone pressed Retry. The new daemon adopts
            // the agents still running. Only a restart this launch is carrying out keeps the
            // reconnect from starting a second one beside it.
            let restartUnderWay = daemons.isRestarting(home: environment.home) || daemons.stoppedByPerson(home: environment.home)
            guard startsDaemon || owned && (crashed(environment.home) || !restartUnderWay) else {
                // The Chief home's daemon: only its host starts it (cx-ebm.54). Ask the host, so a
                // restored Chief chat connects after a relaunch without Home being shown (#25570).
                if !owned, !environment.isAttached, let startOwner, await startOwner() {
                    throw AgentPaneHostError.chiefStarting
                }
                guard owned || environment.isAttached else { throw AgentPaneHostError.chiefStopped }
                // A handoff (another host of this home), or a person's restart from any pane, is
                // stopping it: the start that follows ends this without the person, so the pane
                // stays quiet meanwhile. An attached daemon is another app's to start, never this
                // app's: its stop stays quiet too, and the pane finds it when it is back.
                throw AgentPaneHostError.daemonRestarting
            }
        } catch AcpmuxStatusClient.Failure.noWebSocket {
            logger.error("acpmux status returned no websocket socket=\(environment.socketPath, privacy: .public)")
            throw failure(environment, .noWebSocket, detail: environment.socketPath)
        } catch let error as AgentPaneHostError {
            throw error
        } catch is AgentPaneDeadlineExceeded {
            // No answer by the lookup's deadline: a slow daemon is not a dead one, so nothing is
            // stopped or started; the page asks again with a fresh lookup (``AgentPaneHostError/timedOut``).
            logger.error("acpmux status unanswered by the lookup's deadline socket=\(environment.socketPath, privacy: .public)")
            throw AgentPaneHostError.timedOut
        } catch let refusal as AcpmuxServerPeer.Refusal {
            throw Self.refused(refusal, environment, startsDaemons: owned)
        } catch AcpmuxStatusClient.Failure.closed
            where crashed(environment.home) || AcpmuxServerPeer.socketPeer(socketPath: environment.socketPath) == nil {
            // The daemon exited while this lookup waited for its answer (its close ends the wait
            // before the lookup's deadline): a crash leaves its daemon.pid, a SIGTERM removes it
            // and nothing listens on the socket then. The pane asks again, and that lookup starts one.
            logger.error("acpmux exited while a lookup waited socket=\(environment.socketPath, privacy: .public)")
            throw failure(environment, .exited, detail: "it exited while the app waited for its answer")
        } catch {
            logger.error("acpmux status failed error=\(String(describing: error), privacy: .public)")
            throw failure(environment, .other, detail: String(describing: error))
        }
        do {
            Self.markLookup("spawn_start", owned: owned)
            let launched = try await daemons.launch(environment, adoption: adoption)
            Self.markLookup("spawn_ready", owned: owned)
            // A signed daemon ignores the spawn key: it takes the key by this app's signature.
            if let status = await Self.startedStatus(environment, until: deadline), status.serves(home: environment.home) {
                _ = await AcpmuxPersonKey.enroll(status, environment: environment,
                                                 mayHandOff: Self.mayHandOff(after: launched), daemons: daemons)
                approver?.register(environment)
            }
            return launched.endpoint
        } catch AcpmuxDaemonLauncher.Failure.exited {
            logger.error("acpmux launcher exited before ready log=\(environment.logPath, privacy: .public)")
            // Another client may have started the daemon first; the loser exits because the
            // socket is taken. Ask the winner, checked as on the paths above: it serves this
            // app's home, and it gets this launch's person key before a pane connects. A signed
            // daemon gets the key only by enroll, and a pane that connects first proves nothing,
            // so every Allow stayed refused until the app relaunched (cosmic-gray, 2026-10-24).
            // A reconnect's rule: this branch never stops the winner (`mayHandOff: false`).
            do {
                guard let status = await Self.startedStatus(environment, until: deadline) else {
                    throw failure(environment, .exited, detail: "no daemon answers after the launch exited")
                }
                guard status.serves(home: environment.home) else { throw Self.foreignHome(status, environment) }
                _ = await AcpmuxPersonKey.enroll(status, environment: environment, mayHandOff: false)
                approver?.register(environment)
                return try await Self.verifiedEndpoint(environment, until: deadline)
            } catch let error as AgentPaneHostError {
                throw error
            } catch let refusal as AcpmuxServerPeer.Refusal {
                throw Self.refused(refusal, environment, startsDaemons: owned)
            } catch {
                throw failure(environment, .exited, detail: String(describing: error))
            }
        } catch AcpmuxDaemonLauncher.Failure.refused(let why) {
            logger.error("acpmux daemon refused to start: \(why, privacy: .public)")
            throw failure(environment, .refused(why), detail: why)
        } catch is AgentPaneDeadlineExceeded {
            logger.error("acpmux launcher timed out log=\(environment.logPath, privacy: .public)")
            throw AgentPaneHostError.timedOut
        } catch {
            logger.error("acpmux launcher failed error=\(String(describing: error), privacy: .public) log=\(environment.logPath, privacy: .public)")
            throw failure(environment, .other, detail: String(describing: error))
        }
    }
}
