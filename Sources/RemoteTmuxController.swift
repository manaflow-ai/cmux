import AppKit
import Foundation
import CmuxSettings
import Observation
import OSLog

/// Coordinates cmux's mirroring of remote tmux servers.
///
/// Owns one ``RemoteTmuxSSHTransport`` per endpoint (keyed by
/// ``RemoteTmuxHost/connectionHash`` — destination + port + identity + transport) and
/// is the entry point the socket/CLI layer and (later) the UI call into. It is
/// `@MainActor` because it will own sidebar/workspace state as the feature
/// grows; today it performs discovery by delegating to the per-host transport
/// actor.
///
/// Constructed once and held by `AppDelegate` (no global singleton), so it can
/// be reached from the v2 socket dispatcher via `AppDelegate.shared`.
@MainActor
final class RemoteTmuxController {
    typealias MirrorTabActivity = RemoteTmuxMirrorTabActivity

    /// Diagnostic logger (not user-facing) for mirror lifecycle events such as a
    /// ControlMaster that couldn't be confirmed ready before the attach burst.
    nonisolated static let logger = Logger(subsystem: "com.cmuxterm.app", category: "RemoteTmux")

    /// Per-endpoint SSH transports (keyed by ``RemoteTmuxHost/connectionHash``),
    /// owned by ``RemoteTmuxController`` and delegated to for discovery + master teardown.
    let transportRegistry = RemoteTmuxTransportRegistry()

    /// Per-host sidebar origin colors, owned here (not an ambient global) so every
    /// window resolves a destination to the same palette slot for the app session.
    let hostColorRegistry = RemoteHostColorRegistry()

    /// Live `tmux -CC` control connections keyed by `connectionHash\u{1}session`
    /// (see ``connectionKey(host:sessionName:)``), so repeated attach requests for
    /// the same endpoint+session reuse the existing connection.
    private var connectionsByHostSession: [String: RemoteTmuxControlConnection] = [:]
    private var connectionObserverTokensByHostSession: [String: RemoteTmuxControlConnection.ObserverToken] = [:]
    /// How many `remote.tmux.attach` requests are waiting on each connection right now. A request
    /// that gives up releases only its own interest; see ``attachControlStreamWhenReady(host:sessionName:createIfMissing:deadline:clock:)``.
    private var controlAttachWaitsByConnection: [ObjectIdentifier: Int] = [:]
    /// Per-session channels scoping a shared multiplexed view connection down to a
    /// single tmux session, keyed like ``connectionsByHostSession``. Non-private so
    /// the ``RemoteTmuxController+Multiplexer`` extension (a separate file) can wire
    /// and tear them down.
    var channelsByHostSession: [String: RemoteTmuxSessionChannel] = [:]

    /// Hosts whose stream was last seen waiting for credentials, keyed by connection hash.
    ///
    /// Lives on the controller so it outlives the view. A stream that parks on a passcode is
    /// torn down by `onEnded` -> `teardownMultiplexedHost`, which removes the view from
    /// `multiplexedViewsByHost`, so a reader at give-up time can find neither the connection
    /// nor the view. Latching on either of those was the original bug relocated, not fixed.
    /// (Declared here rather than in the multiplexer extension because extensions cannot hold
    /// stored properties; the ledger type stays next to its users.)
    var hostAuth = HostAuthLedger()

    /// How long a shared connection's attach may stay quiet in each phase before it is
    /// called stalled. Given to each new view; a test shortens these.
    var attachQuietLimits = RemoteTmuxAttachProgress.QuietLimits.standard

    var newSessionEnvironment: RemoteTmuxNewSessionEnvironment
    /// In-flight routed New Workspace requests, keyed by their requesting manager.
    /// Keeping the task here makes the lifetime explicit and lets a second request for
    /// the same window cancel the stale request before it can attach an unexpected tab.
    private var newSessionTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    /// The request identity currently authorized to create a session in each window.
    /// A cancelled task may finish an SSH round trip after replacement, so the identity
    /// check must guard the attach transition as well as task cleanup.
    var newSessionRequestIDs: [ObjectIdentifier: UUID] = [:]
    /// Multiplexer requests remain current after their task queues the shared-stream
    /// command, until the reconcile admits (or rejects) that session.
    private var pendingMultiplexNewSessionRequests: [ObjectIdentifier: UUID] = [:]
    /// Completion callbacks for sessions created through a shared multiplexer stream.
    /// The stream publishes the new mirror asynchronously, so the callback fires from
    /// the reconcile that actually admits the workspace.
    var pendingMultiplexNewSessionCompletions: [String: (Bool) -> Void] = [:]
    /// The requesting manager for each pending routed multiplexed session. The shared
    /// view's callback normally reconciles into the manager that owns an existing mirror,
    /// which can differ from the window that initiated New Workspace.
    var pendingMultiplexNewSessionManagers: [String: RemoteTmuxWeakTabManager] = [:]
    /// Routed sessions that were created but could not be admitted. Keep them out of later
    /// reconciles while cleanup is in flight; ordinary admission tombstones clear when the
    /// session disappears, while reset cleanup tombstones remain until host teardown.
    var blockedMultiplexNewSessionKeys: Set<String> = []
    /// Routed creates whose tracked command was interrupted after tmux may have accepted it.
    /// Keep them blocked until the exact-name kill succeeds or the host is torn down; a missing
    /// topology row during reconnect is not proof that the remote session never existed.
    var pendingMultiplexNewSessionCleanupKeys: Set<String> = []
    /// Authoritative view snapshots that omitted an accepted routed session. One miss can race
    /// the topology publication immediately after `new-session`; two establish disappearance.
    var pendingMultiplexNewSessionMisses: [String: Int] = [:]

    init(newSessionEnvironment: RemoteTmuxNewSessionEnvironment = .live) {
        self.newSessionEnvironment = newSessionEnvironment
    }

    /// Synchronous read of the `remoteTmux` beta flag for AppKit/socket paths
    /// that run outside the SwiftUI update cycle. Resolves the same catalog key
    /// the settings store persists to, so the catalog stays the single source
    /// of the key, decode, and default. SwiftUI binds via
    /// `@LiveSetting(\.betaFeatures.remoteTmux)`.
    nonisolated static var isEnabled: Bool {
        let key = SettingCatalog().betaFeatures.remoteTmux
        return Bool.decodeFromUserDefaults(UserDefaults.standard.object(forKey: key.userDefaultsKey)) ?? key.defaultValue
    }

    /// Returns (creating if needed) the transport for a host.
    func transport(for host: RemoteTmuxHost) -> RemoteTmuxSSHTransport {
        transportRegistry.transport(for: host)
    }

    /// Discovers the tmux sessions on a host.
    func listSessions(host: RemoteTmuxHost) async throws -> [RemoteTmuxSession] {
        try await transport(for: host).listSessions()
    }

    /// Tears down a host's shared SSH master (used when removing a host).
    func disconnect(host: RemoteTmuxHost) async {
        await transportRegistry.disconnectMaster(host: host)
    }

    /// Warms and confirms the host's shared SSH ControlMaster before a per-session
    /// `tmux -CC attach` burst (the single shared gate for every bulk-mirror
    /// entrypoint), so the `ControlMaster=auto` attaches ride a ready master instead
    /// of racing to create it on a cold first attach (#6732).
    ///
    /// Fails closed: an unconfirmed master throws rather than firing the burst into
    /// the exact cold-master race the gate prevents. Callers invoke this *before*
    /// creating any session mirrors, so a throw needs no workspace teardown and the
    /// user can re-attach once the master is warm. The common cold start still
    /// returns `true` (the warmup's single-creator open succeeds), so only the
    /// genuinely-unready case is blocked.
    func ensureControlMasterReadyForBurst(host: RemoteTmuxHost) async throws {
        let ready = try await transport(for: host).ensureMasterReady()
        // The warmup's SSH work runs in a shared unstructured task and isn't
        // cancellation-aware, so a caller cancelled meanwhile (e.g. a v2VmCall
        // timeout) only learns of it here — bail before treating not-ready as a hard
        // failure and before the caller's next irreversible step.
        try Task.checkCancellation()
        guard ready else {
            // Log the non-sensitive connection hash, not the SSH destination (which
            // can carry a username / internal host / IP) — keeps collected diagnostics clean.
            Self.logger.warning("remote-tmux: ControlMaster not confirmed ready [\(host.connectionHash, privacy: .public)]; aborting attach burst")
            // `.unreachable` already means "the SSH master could not be opened"; its
            // localized "host unreachable: %@" message takes the destination as detail.
            throw RemoteTmuxError.unreachable(host.destination)
        }
    }

    // MARK: - Control connections (tmux -CC mirroring)

    /// Attaches a `tmux -CC` control connection to `sessionName` on `host`,
    /// reusing an existing live connection for the same host+session.
    @discardableResult
    func attach(
        host: RemoteTmuxHost,
        sessionName: String,
        createIfMissing: Bool = false
    ) throws -> RemoteTmuxControlConnection {
        try refuseARouteTheLiveConnectionDoesNotUse(host)
        let key = Self.connectionKey(host: host, sessionName: sessionName)
        if let existing = connectionsByHostSession[key] {
            if !existing.exited { return existing }
            // Replace a dead connection — fully tear down the old one first so
            // its ssh process, stdin fd, stream continuation and ingest task
            // don't leak.
            removeCachedConnection(forKey: key)?.stop()
        }
        let connection = RemoteTmuxControlConnection(
            host: host,
            sessionName: sessionName,
            attachMode: .forCreateIfMissing(createIfMissing)
        )
        // Insert only after a successful launch, so a failed `start()` never
        // leaves a dead (never-started, `exited == false`) connection that a
        // later attach would wrongly reuse.
        try connection.start()
        cacheConnection(connection, key: key)
        return connection
    }

    /// Attaches a single control connection and returns success only after tmux has
    /// emitted `%enter`. Before launching the long-lived control stream, run a
    /// BatchMode tmux probe through the shared transport so auth/session failures
    /// are reported synchronously instead of looking like a successful attach.
    ///
    /// The whole attach, ssh preflight included, gets `deadline`, which does not run while the
    /// control connection holds for its transport's own login (see
    /// ``waitOutFirstAttachDeadline(_:connections:clock:)``). A login that needs a security-key
    /// tap can take longer than `deadline` and is still working. Past the deadline the attach is
    /// cancelled, which kills a preflight ssh still running, and this throws
    /// ``RemoteTmuxAttachDeadlineExceeded``. It throws the same past ``controlAttachCeiling``,
    /// which logins do not pause.
    func attachControlStreamWhenReady(
        host: RemoteTmuxHost,
        sessionName: String,
        createIfMissing: Bool = false,
        deadline: Duration = RemoteTmuxController.controlAttachDeadline,
        clock: any Clock<Duration> = ContinuousClock()
    ) async throws -> [String]? {
        // The deadline pauses only for a login on the connection this attach has acquired. Before
        // that, while the preflight runs, another attach's login on the cached connection is no
        // reason to keep this one waiting.
        let acquired = AcquiredControlConnection()
        let first = try await withThrowingTaskGroup(of: ControlAttachOutcome.self) { group in
            group.addTask { @MainActor in
                .attached(try await self.attachControlStreamUnbounded(
                    host: host, sessionName: sessionName, createIfMissing: createIfMissing,
                    acquired: acquired))
            }
            group.addTask { @MainActor in
                await Self.waitOutFirstAttachDeadline(deadline, connections: {
                    acquired.connection.map { [$0] } ?? []
                }, clock: clock)
                return .deadlinePassed
            }
            // The deadline above can pause again and again: a reused connection that is
            // reconnecting starts a new login hold on every attempt. The caller waits on a fixed
            // budget, so the attach answers by the ceiling however many logins it sat through.
            let ceiling = Self.controlAttachCeiling(deadline: deadline)
            group.addTask { @MainActor in
                do {
                    try await clock.sleep(for: ceiling)
                } catch {
                    return .deadlinePassed
                }
                return .ceilingPassed
            }
            defer { group.cancelAll() }
            return try await group.next() ?? .deadlinePassed
        }
        switch first {
        case let .attached(sshArgv):
            return sshArgv
        case .deadlinePassed:
            // A cancelled caller wakes the deadline children too, and one of them can answer
            // before the attach has unwound. That is a cancellation, not a timeout.
            try Task.checkCancellation()
            throw RemoteTmuxAttachDeadlineExceeded(deadline: deadline)
        case .ceilingPassed:
            try Task.checkCancellation()
            throw RemoteTmuxAttachDeadlineExceeded(deadline: Self.controlAttachCeiling(deadline: deadline))
        }
    }

    /// How long ``attachControlStreamWhenReady(host:sessionName:createIfMissing:deadline:clock:)``
    /// waits by default, not counting a transport's own login.
    nonisolated static let controlAttachDeadline: Duration = .seconds(60)

    /// The longest ``attachControlStreamWhenReady(host:sessionName:createIfMissing:deadline:clock:)``
    /// waits in all, logins included: the deadline, one login window, and the fresh deadline a
    /// finished login gets. A first attach with one login fits inside it. A caller that waits on
    /// a fixed budget, such as `cmux rpc` through `CMUXTERM_CLI_RESPONSE_TIMEOUT_SEC`, needs more
    /// than this to hear the attach's answer.
    nonisolated static let controlAttachCeiling: Duration = controlAttachCeiling(deadline: controlAttachDeadline)

    nonisolated static func controlAttachCeiling(deadline: Duration) -> Duration {
        deadline * 2 + RemoteTmuxControlConnection.defaultTransportLoginWindow
    }

    private enum ControlAttachOutcome: Sendable {
        case attached([String]?)
        case deadlinePassed
        case ceilingPassed
    }

    #if DEBUG
    /// Runs after an attach's preflight returns and before the attach checks for cancellation, so a
    /// test can cancel in exactly that window.
    var afterControlAttachPreflightForTesting: (@MainActor () async -> Void)?
    #endif

    /// The control connection an attach is waiting on, once its preflight has finished.
    @MainActor private final class AcquiredControlConnection {
        var connection: RemoteTmuxControlConnection?
    }

    private func attachControlStreamUnbounded(
        host: RemoteTmuxHost,
        sessionName: String,
        createIfMissing: Bool,
        acquired: AcquiredControlConnection
    ) async throws -> [String]? {
        try refuseARouteTheLiveConnectionDoesNotUse(host)
        if let sshArgv = try await preflightControlAttach(
            host: host,
            sessionName: sessionName,
            createIfMissing: createIfMissing
        ) {
            return sshArgv
        }

        #if DEBUG
        await afterControlAttachPreflightForTesting?()
        #endif
        // The preflight checks for cancellation inside each ssh command, not after its last one
        // drains, and the deadline can land there. Its caller has already been told the attach
        // failed, so nothing may be launched or replaced from here on.
        try Task.checkCancellation()
        // `attach` hands back a live connection it finds cached, and that one belongs to whoever
        // started it, another attach or a mirror.
        let reused = connectionsByHostSession[Self.connectionKey(host: host, sessionName: sessionName)]
            .map { !$0.exited } ?? false
        let connection = try attach(
            host: host,
            sessionName: sessionName,
            createIfMissing: createIfMissing
        )
        if !reused { connection.launchedByControlAttach = true }
        acquired.connection = connection
        let waitID = ObjectIdentifier(connection)
        controlAttachWaitsByConnection[waitID, default: 0] += 1
        // Reported by `remote.tmux.state`. Recorded in the same main-actor turn that registers the
        // wait below, so seeing it means this attach is waiting on the connection.
        connection.record("control-attach-waiting waiters=\(controlAttachWaitsByConnection[waitID] ?? 0)")
        let connected = await connection.waitUntilConnected()
        if let waits = controlAttachWaitsByConnection[waitID], waits > 1 {
            controlAttachWaitsByConnection[waitID] = waits - 1
        } else {
            controlAttachWaitsByConnection[waitID] = nil
        }
        // A cancelled wait answers false, but control mode can win that race. A connection the
        // caller no longer expects must not stay cached and mirroring either.
        guard connected, !Task.isCancelled else {
            // Stop it only when nobody has it: no attach on it completed, no other attach is waiting
            // on it, no mirror has picked it up, and it was not someone else's before an attach
            // launched it. A connection another, cancelled attach launched has no owner left. One
            // that has ended is always cleaned up.
            let ownedElsewhere = connection.handedOffByControlAttach
                || (reused && !connection.launchedByControlAttach)
                || controlAttachWaitsByConnection[waitID] != nil
                || sessionMirrors.values.contains { ($0.connection as? RemoteTmuxControlConnection) === connection }
            if connection.exited || !ownedElsewhere {
                stopCachedConnectionIfCurrent(connection, host: host, sessionName: sessionName)
            }
            try Task.checkCancellation()
            // A transport that signs in by itself ends a first attach whose login went unanswered,
            // and the prompt it latched says the host wants a sign-in, as a mirror's attach reports.
            if connection.exited, connection.isAwaitingCredentials {
                throw RemoteTmuxError.authenticationRequired(host.destination)
            }
            throw RemoteTmuxError.unreachable("tmux control stream ended before attach for \(host.destination)")
        }
        connection.handedOffByControlAttach = true
        return nil
    }

    private func stopCachedConnectionIfCurrent(
        _ connection: RemoteTmuxControlConnection,
        host: RemoteTmuxHost,
        sessionName: String
    ) {
        let key = Self.connectionKey(host: host, sessionName: sessionName)
        guard connectionsByHostSession[key] === connection else { return }
        removeCachedConnection(forKey: key)?.stop()
    }

    func cacheConnection(_ connection: RemoteTmuxControlConnection, key: String? = nil) {
        let key = key ?? Self.connectionKey(host: connection.host, sessionName: connection.sessionName)
        connectionsByHostSession[key] = connection
        connectionObserverTokensByHostSession[key] = connection.addObserver(
            onSessionChanged: { [weak self, weak connection] oldName, newName in
                guard let self, let connection else { return }
                self.handleCachedConnectionSessionNameChanged(
                    connection: connection,
                    oldName: oldName,
                    newName: newName
                )
            }
        )
    }

    /// Socket-only attaches also own live streams, even when no mirror exists.
    func cachedControlHost(sharingEndpointWith host: RemoteTmuxHost) -> RemoteTmuxHost? {
        connectionsByHostSession.values.first {
            !$0.exited && $0.host.connectionHash == host.connectionHash
        }?.host
    }

    /// The control streams own whether authentication is pending. A login workspace is
    /// optional: the CLI can authenticate a shared stream before any mirror exists.
    func hasPendingAuthentication(host: RemoteTmuxHost) -> Bool {
        let key = host.connectionHash
        if multiplexedViewsByHost[key]?.connection?.awaitingInteractiveAuth == true { return true }
        return connectionsByHostSession.values.contains {
            $0.host.connectionHash == key && $0.awaitingInteractiveAuth
        }
    }

    @discardableResult
    private func removeCachedConnection(forKey key: String) -> RemoteTmuxControlConnection? {
        guard let connection = connectionsByHostSession.removeValue(forKey: key) else { return nil }
        if let token = connectionObserverTokensByHostSession.removeValue(forKey: key) {
            connection.removeObserver(token)
        }
        return connection
    }

    private func handleCachedConnectionSessionNameChanged(
        connection: RemoteTmuxControlConnection,
        oldName: String,
        newName: String
    ) {
        let oldKey = Self.connectionKey(host: connection.host, sessionName: oldName)
        let newKey = Self.connectionKey(host: connection.host, sessionName: newName)
        guard oldKey != newKey else { return }
        if let existing = connectionsByHostSession[newKey], existing !== connection { return }
        if connectionsByHostSession[oldKey] === connection {
            connectionsByHostSession.removeValue(forKey: oldKey)
            connectionsByHostSession[newKey] = connection
            if let token = connectionObserverTokensByHostSession.removeValue(forKey: oldKey) {
                connectionObserverTokensByHostSession[newKey] = token
            }
            return
        }
        guard let currentKey = connectionsByHostSession.first(where: { $0.value === connection })?.key,
              currentKey != newKey else {
            if let token = connectionObserverTokensByHostSession.removeValue(forKey: oldKey) {
                connectionObserverTokensByHostSession[newKey] = token
            }
            return
        }
        connectionsByHostSession.removeValue(forKey: currentKey)
        connectionsByHostSession[newKey] = connection
        if let token = connectionObserverTokensByHostSession.removeValue(forKey: currentKey) {
            connectionObserverTokensByHostSession[newKey] = token
        }
    }

    /// Ensures the requested session is attachable via non-interactive tmux
    /// commands. Returns an auth-required outcome when BatchMode SSH cannot prompt;
    /// returns `nil` when the control stream may be launched.
    private func preflightControlAttach(
        host: RemoteTmuxHost,
        sessionName: String,
        createIfMissing: Bool
    ) async throws -> [String]? {
        let transport = transport(for: host)

        do {
            try await transport.assertMinimumTmuxVersion(checkClientWhenNoServer: createIfMissing)
            let existing = try await transport.runTmux(["has-session", "-t", sessionName])
            if existing.succeeded {
                return nil
            }
            if let sshArgv = Self.authRequiredAttachArgv(host: host, result: existing) {
                return sshArgv
            }

            guard createIfMissing else {
                throw RemoteTmuxError.commandFailed(exitCode: existing.exitCode, stderr: existing.stderr)
            }

            let created = try await transport.runTmux(["new-session", "-d", "-s", sessionName])
            guard created.succeeded else {
                if let sshArgv = Self.authRequiredAttachArgv(host: host, result: created) {
                    return sshArgv
                }
                throw RemoteTmuxError.commandFailed(exitCode: created.exitCode, stderr: created.stderr)
            }
            return nil
        } catch let error as RemoteTmuxError {
            if case .commandFailed(_, let stderr) = error,
               RemoteTmuxSSHTransport.indicatesInteractiveRetryWillHelp(stderr) {
                return host.interactiveAuthInvocation()
            }
            throw error
        }
    }

    // MARK: - Sidebar mirroring (P3, initial increment)

    /// Changes whenever the active mirror set changes. Sidebar presentation caches use this
    /// generation to refresh their destination snapshot without scanning all mirrors on every row
    /// refresh.
    private(set) var hostDestinationsGeneration: UInt64 = 0

    /// Active session→workspace mirrors keyed `connectionHash\u{1}session`
    /// (see ``connectionKey(host:sessionName:)``).
    var sessionMirrors: [String: RemoteTmuxSessionMirror] = [:]

    let mirrorMembership = RemoteTmuxMirrorMembership()

    @discardableResult
    func insertSessionMirror(_ mirror: RemoteTmuxSessionMirror, forKey key: String) -> RemoteTmuxSessionMirror? {
        let replaced = sessionMirrors.updateValue(mirror, forKey: key)
        hostDestinationsGeneration &+= 1
        mirrorMembership.replace(old: replaced, with: mirror)
        return replaced
    }

    @discardableResult
    func removeSessionMirror(forKey key: String) -> RemoteTmuxSessionMirror? {
        guard let removed = sessionMirrors.removeValue(forKey: key) else { return nil }
        hostDestinationsGeneration &+= 1
        mirrorMembership.remove(removed)
        return removed
    }

    /// Outstanding login offers, keyed by ``RemoteTmuxHost/connectionHash``.
    ///
    /// See ``RemoteTmuxLoginOffers`` for why the slot is reserved before the workspace is
    /// created and released only on a successful connect.
    var loginOffers = RemoteTmuxLoginOffers()

    /// Hosts with a login waiter running, and the task doing the waiting. Folding a repeat
    /// auth-required into an existing offer must not start a second waiter.
    ///
    /// The task is held rather than fire-and-forget so it can be cancelled: a waiter that
    /// outlives the offer it was created for keeps probing a master nobody is waiting on, and
    /// nothing else could stop it.
    var hostsWaitingForAuth: Set<String> = []
    var authWaitTasks: [String: Task<Void, Never>] = [:]
    /// Identifies which waiter owns a host's registration, so a cancelled one cannot retract the
    /// registration of the waiter that replaced it.
    var authWaitIds: [String: UInt64] = [:]
    var authWaitGeneration: UInt64 = 0

    /// Multiplexer mode: one shared `tmux -CC` view connection per host (keyed by
    /// ``RemoteTmuxHost/connectionHash``); the per-session channels scoping it live in
    /// ``channelsByHostSession``.
    var multiplexedViewsByHost: [String: RemoteTmuxViewConnection] = [:]
    /// Hosts whose shared view is waiting for pending routed sessions to be killed before
    /// teardown. New routed requests and reconcile admissions are rejected while this is set.
    var pendingMultiplexHostStops: Set<String> = []
    /// Closures that must run after a delayed shared-view stop (for example, closing dead
    /// workspaces after the view has dropped all of its mirrors).
    var pendingMultiplexHostStopCompletions: [String: [() -> Void]] = [:]
    /// Multiplexer user intents by host: pending kills, deliberate local detaches,
    /// and the one new session that should be selected when it surfaces. The pure
    /// reconciler follows/prunes these by stable session id so name reuse stays safe.
    var multiplexIntentsByHost: [String: RemoteTmuxMultiplexReconciler.Intents] = [:]
    /// The hidden view connection's own `$id` per host. A changed id means the tmux
    /// server restarted and may have reused `$N`s, so all id-scoped intents are stale.
    var viewEpochSessionIdByHost: [String: Int] = [:]
    /// A pending local title from the initial multiplexed attach. It is consumed by the first
    /// workspace that the shared stream publishes, matching the dedicated mirror path's
    /// `workspaceName` semantics. It must be host-scoped because the stream publishes sessions
    /// asynchronously after the attach call returns.
    var pendingMultiplexWorkspaceNamesByHost: [String: String] = [:]
    /// An explicit CLI attach restricts a multiplexed host to one remote session.
    /// Bulk `ssh-tmux` attaches clear this filter before reconciling the view.
    var requestedMultiplexSessionByHost: [String: String] = [:]

    /// In-flight attach guards and kill-on-close markers for remote tmux mirrors.
    let windowRegistry = RemoteTmuxWindowRegistry()

    /// The subset of `sessions` not yet mirrored for `host`: stable tmux ids beat
    /// mutable names so bulk discovery can't duplicate mid-rename (#7362, #7365).
    /// Stream-reported ids win; discovery-seeded ids cover the pre-`%enter` gap.
    func unmirroredSessions(_ sessions: [RemoteTmuxSession], host: RemoteTmuxHost) -> [RemoteTmuxSession] {
        let mirrors = sessionMirrors.values.filter { $0.host.connectionHash == host.connectionHash }
        return Self.unmirroredSessions(sessions, mirroredSessionIds: Set(mirrors.compactMap { $0.connection.sessionId ?? $0.seededSessionId }), mirroredNames: Set(mirrors.map(\.sessionName)))
    }

    /// Mirrors each not-yet-mirrored session into `manager` (one failure must not
    /// abort the rest). Applies ``unmirroredSessions(_:host:)`` stable-id de-dup
    /// itself so every bulk entrypoint survives a rename race with raw input.
    ///
    /// `workspaceName` (`cmux ssh-tmux --name`) applies to the first
    /// newly-mirrored session only: a bulk mirror has no unambiguous target.
    func mirrorSessions(_ sessions: [RemoteTmuxSession], host: RemoteTmuxHost, into manager: TabManager, workspaceName: String? = nil) {
        // Not loop position: an earlier session can throw or no-op
        // (`mirrorSession` returns false), silently swallowing the name.
        var appliedWorkspaceName = workspaceName == nil
        for session in unmirroredSessions(sessions, host: host) {
            do {
                let mirrored = try mirrorSession(
                    host: host,
                    sessionName: session.name,
                    sessionId: Self.tmuxSessionNumericId(session.id),
                    into: manager,
                    customTitle: appliedWorkspaceName ? nil : workspaceName
                )
                if mirrored, !appliedWorkspaceName {
                    appliedWorkspaceName = true
                }
            } catch {
                #if DEBUG
                cmuxDebugLog("remote-tmux: mirror session failed")
                #endif
            }
        }
    }

    /// Mirrors a single tmux session into a new workspace in `tabManager` (idempotent).
    /// `sessionId` seeds discovery's stable id for de-dup before the stream reports it.
    /// `customTitle` is a local-only display title: unlike an interactive rename
    /// of a mirrored workspace it must not `rename-session` on the remote host.
    /// `select` selects the new workspace on creation (a user-initiated New
    /// Workspace); bulk attach keeps the default so discovery never steals focus.
    @discardableResult
    func mirrorSession(
        host: RemoteTmuxHost,
        sessionName: String,
        sessionId: Int? = nil,
        into tabManager: TabManager,
        customTitle: String? = nil,
        select: Bool = false
    ) throws -> Bool {
        let key = Self.connectionKey(host: host, sessionName: sessionName)
        guard sessionMirrors[key] == nil else { return false }
        // Admit the connection and workspace as one active-manager acquisition:
        // a finalized window must start neither the ssh process nor a workspace.
        // Within the acquisition, attach (and start the ssh process) BEFORE
        // creating the workspace, so a failed connection doesn't leave an
        // orphaned empty mirror workspace in the sidebar.
        guard try tabManager.acquireOptionalWorkspaceIfActive({ () throws -> RemoteTmuxSessionMirror? in
            let connection = try attach(host: host, sessionName: sessionName)
            guard let mirror = createMirrorWorkspace(
                host: host,
                sessionName: sessionName,
                sessionId: sessionId,
                connection: connection,
                into: tabManager,
                customTitle: customTitle,
                select: select
            ) else {
                connection.stop()
                return nil
            }
            return mirror
        }) != nil else {
            return false
        }
        return true
    }

    /// Builds a mirror workspace for one session and registers it. Shared by the GA
    /// dedicated-connection path (``mirrorSession``) and the multiplexer, which passes
    /// a per-session channel as the source instead of a dedicated connection.
    @discardableResult
    func createMirrorWorkspace(
        host: RemoteTmuxHost,
        sessionName: String,
        sessionId: Int?,
        connection: any RemoteTmuxSessionSource,
        into tabManager: TabManager,
        customTitle: String? = nil,
        select: Bool
    ) -> RemoteTmuxSessionMirror? {
        let key = Self.connectionKey(host: host, sessionName: sessionName)
        // Gated creation: a finalized window manager admits no new workspace,
        // and a mirror without a workspace is unrepresentable, so the caller
        // gets nil and owns the connection's cleanup.
        guard let workspace = tabManager.addWorkspaceIfActive(
            title: sessionName, titleSource: .auto,
            select: select,
            autoWelcomeIfNeeded: false,
            applyCreationTitleAsCustomTitle: false
        ) else { return nil }
        workspace.isRemoteTmuxMirror = true
        // Identity pairs the connection pushes into the remote SESSION
        // environment on attach and every reconnect (issue #833). Workspace id
        // is published under both keys, matching the SSH-workspace bootstrap
        // convention (`CMUX_TAB_ID` is the legacy alias). No socket path: the
        // ssh-tmux transport has no relay, so a local path would be dead on the
        // remote — see ``RemoteTmuxControlConnection/pushMirrorSessionEnvironment()``.
        // A multiplexed channel publishes the same pairs into its own real session
        // rather than the hidden view session the shared stream is attached to; see
        // ``RemoteTmuxSessionChannel/setMirrorEnvironment(_:)``.
        connection.setMirrorEnvironment([
            "CMUX_WORKSPACE_ID": workspace.id.uuidString,
            "CMUX_TAB_ID": workspace.id.uuidString,
        ])
        workspace.remoteTmuxWindowOrderSync = { [weak self, weak workspace] orderedPanelIds, verification in
            guard let self, let workspace else { return false }
            return self.handleMirrorWindowsReordered(
                workspaceId: workspace.id,
                orderedPanelIds: orderedPanelIds,
                verification: verification
            )
        }
        let mirror = RemoteTmuxSessionMirror(
            host: host,
            sessionName: sessionName,
            seededSessionId: sessionId,
            connection: connection,
            tabManager: tabManager,
            workspace: workspace,
            onControlPaneRemoved: TerminalController.remoteTmuxControlPaneRemovalHandler(),
            onControlSurfaceRemoved: TerminalController.remoteTmuxControlSurfaceRemovalHandler(
                workspaceID: workspace.id
            )
        )
        if let customTitle, !customTitle.isEmpty {
            tabManager.setCustomTitle(
                tabId: workspace.id,
                title: customTitle,
                source: .user,
                propagateToRemoteTmux: false
            )
        }
        insertSessionMirror(mirror, forKey: key)
        return mirror
    }

    /// Whether any dedicated control connection is attached to the given host.
    func hasCachedConnection(hostHash: String) -> Bool {
        connectionsByHostSession.values.contains { $0.host.connectionHash == hostHash }

    }

    // MARK: - Create / destroy propagation (P5)

    /// Every mirrored workspace's destination, in one pass. A sidebar refresh resolves
    /// colors for many rows at once. Derived fresh per call
    /// rather than cached: ``RemoteTmuxSessionMirror/mirroredWorkspaceId`` follows a weak
    /// workspace reference, so an index kept alongside `sessionMirrors` would still be
    /// stale after a workspace closes without the dictionary itself changing.
    func hostDestinationsByWorkspaceId() -> [UUID: String] {
        var destinations: [UUID: String] = [:]
        destinations.reserveCapacity(sessionMirrors.count)
        for mirror in sessionMirrors.values {
            guard let workspaceId = mirror.mirroredWorkspaceId else { continue }
            destinations[workspaceId] = mirror.host.destination
        }
        return destinations
    }

    /// The live-mirror host for `activeTabId`, or nil (create locally). See
    /// ``newSessionHost(activeTabId:entries:)`` for the truth table.
    private func newSessionHost(activeTabId: UUID?) -> RemoteTmuxHost? {
        Self.newSessionHost(
            activeTabId: activeTabId,
            entries: sessionMirrors.values.map { (host: $0.host, workspaceId: $0.mirroredWorkspaceId) }
        )
    }

    func newSessionRequest(in manager: TabManager) -> NewSessionRequest? {
        guard newSessionEnvironment.routesToMirrorHost(),
              let activeTabId = manager.selectedTab?.id,
              let host = mirrorMembership.host(for: activeTabId) else { return nil }
        return NewSessionRequest(host: host, activeTabId: activeTabId, id: UUID())
    }

    func wouldNewWorkspaceSpawnRemote(in manager: TabManager) -> Bool {
        newSessionRequest(in: manager) != nil
    }

    func handleNewWorkspaceRequested(
        in manager: TabManager,
        onCreated: (@MainActor () -> Void)? = nil
    ) -> Bool {
        guard let request = newSessionRequest(in: manager) else { return false }
        let managerID = ObjectIdentifier(manager)
        newSessionTasks[managerID]?.cancel()
        newSessionRequestIDs[managerID] = request.id
        newSessionTasks[managerID] = Task { @MainActor [weak self, weak manager] in
            guard let self else { return }
            defer {
                if self.newSessionRequestIDs[managerID] == request.id,
                   self.pendingMultiplexNewSessionRequests[managerID] != request.id {
                    self.newSessionRequestIDs.removeValue(forKey: managerID)
                    self.newSessionTasks.removeValue(forKey: managerID)
                }
            }
            guard let manager else { return }
            await self.createAndMirrorSession(request, in: manager, onCreated: onCreated)
        }
        return true
    }

    /// Creates a routed session through the host's existing multiplexed control stream.
    /// A shared `tmux -CC` host cannot accept the dedicated SSH attach used by the GA
    /// mirror path, so the command and the later mirror admission must both ride that
    /// one connection.
    @discardableResult
    func createMultiplexedNewSession(
        host: RemoteTmuxHost,
        originatingTabId: UUID,
        manager: TabManager,
        requestID: UUID,
        onCreated: (@MainActor () -> Void)?
    ) -> Bool {
        let hostHash = host.connectionHash
        let managerID = ObjectIdentifier(manager)
        guard !pendingMultiplexHostStops.contains(hostHash) else {
            return false
        }
        guard AppDelegate.shared?.mainWindowContexts.values
            .contains(where: { $0.tabManager === manager }) == true else {
            return false
        }
        guard let view = multiplexedViewsByHost[hostHash],
              let connection = view.connection,
              connection.connectionState == .connected else {
            return false
        }
        let sessionName = "cmux-new-\(UUID().uuidString.lowercased().prefix(12))"
        pendingMultiplexNewSessionRequests[managerID] = requestID
        var intents = multiplexIntentsByHost[hostHash] ?? .init()
        intents.pendingSelect = .init(sessionName: sessionName, originatingTabId: originatingTabId)
        multiplexIntentsByHost[hostHash] = intents
        let completionKey = Self.connectionKey(host: host, sessionName: sessionName)
        pendingMultiplexNewSessionManagers[completionKey] = RemoteTmuxWeakTabManager(manager)
        pendingMultiplexNewSessionCompletions[completionKey] = { [weak self, weak manager] admitted in
            guard let self else { return }
            self.pendingMultiplexNewSessionManagers.removeValue(forKey: completionKey)
            let isCurrent = self.newSessionRequestIDs[managerID] == requestID
                && self.pendingMultiplexNewSessionRequests[managerID] == requestID
            if isCurrent {
                self.pendingMultiplexNewSessionRequests.removeValue(forKey: managerID)
                self.newSessionRequestIDs.removeValue(forKey: managerID)
                self.newSessionTasks.removeValue(forKey: managerID)
                if admitted {
                    self.blockedMultiplexNewSessionKeys.remove(completionKey)
                    onCreated?()
                } else {
                    self.blockedMultiplexNewSessionKeys.insert(completionKey)
                    self.pendingMultiplexNewSessionCleanupKeys.insert(completionKey)
                    if var intents = self.multiplexIntentsByHost[hostHash],
                       intents.pendingSelect?.sessionName == sessionName {
                        intents.pendingSelect = nil
                        self.multiplexIntentsByHost[hostHash] = intents.isEmpty ? nil : intents
                    }
                    self.multiplexedViewsByHost[hostHash]?.killWorkspaceSession(named: sessionName)
                    if let manager,
                       AppDelegate.shared?.mainWindowContexts.values
                         .contains(where: { $0.tabManager === manager }) == true {
                        self.newSessionEnvironment.reportFailure(host, .create, manager)
                    }
                }
                return
            }
            // A newer request owns this manager's pending state. Never remove that
            // request's marker or clear its selection while cleaning up this one.
            if self.pendingMultiplexNewSessionRequests[managerID] == requestID {
                self.pendingMultiplexNewSessionRequests.removeValue(forKey: managerID)
            }
            // A newer request superseded this one after the command was sent. Remove
            // the mirror that briefly surfaced and kill the stale session on the same
            // shared stream; it must never become an unexpected tab.
            self.blockedMultiplexNewSessionKeys.insert(completionKey)
            self.pendingMultiplexNewSessionCleanupKeys.insert(completionKey)
            if admitted, let mirror = self.teardownMultiplexedMirror(key: completionKey) {
                self.closeDeadMirrorWorkspace(mirror.mirroredWorkspace, recordHistory: false)
            }
            self.multiplexedViewsByHost[hostHash]?.killWorkspaceSession(named: sessionName)
        }
        let sent = view.createDetachedSession(named: sessionName) { [weak self] succeeded in
            guard let self, !succeeded else { return }
            self.pendingMultiplexNewSessionCompletions.removeValue(forKey: completionKey)?(false)
        }
        guard sent else {
            pendingMultiplexNewSessionCompletions.removeValue(forKey: completionKey)
            pendingMultiplexNewSessionManagers.removeValue(forKey: completionKey)
            blockedMultiplexNewSessionKeys.remove(completionKey)
            pendingMultiplexNewSessionCleanupKeys.remove(completionKey)
            pendingMultiplexNewSessionMisses.removeValue(forKey: completionKey)
            if pendingMultiplexNewSessionRequests[managerID] == requestID {
                if var intents = multiplexIntentsByHost[hostHash],
                   intents.pendingSelect?.sessionName == sessionName {
                    intents.pendingSelect = nil
                    multiplexIntentsByHost[hostHash] = intents.isEmpty ? nil : intents
                }
                pendingMultiplexNewSessionRequests.removeValue(forKey: managerID)
                if newSessionRequestIDs[managerID] == requestID {
                    newSessionRequestIDs.removeValue(forKey: managerID)
                    newSessionTasks.removeValue(forKey: managerID)
                }
            }
            return false
        }
        view.requestReconcile()
        return true
    }

    /// A mirrored workspace was renamed → `rename-session` on the remote so the
    /// tmux session name tracks the cmux workspace title.
    func handleMirrorWorkspaceRenamed(workspaceId: UUID, title: String?) {
        guard let name = RemoteTmuxHost.controlModeCommandName(title),
              let entry = sessionMirrors.first(where: { $0.value.mirroredWorkspaceId == workspaceId })
        else { return }
        let mirror = entry.value
        let oldName = mirror.sessionName
        guard name != oldName, mirror.connection.connectionState == .connected else { return }
        // Target by the stable session id when known, so the rename can't race a
        // prior rename's name.
        guard let target = mirror.connection.sessionId.map({ "$\($0)" })
            ?? RemoteTmuxHost.controlModeLineSafeName(oldName).map(RemoteTmuxHost.shellSingleQuoted)
        else { return }
        _ = mirror.connection.send("rename-session -t \(target) \(RemoteTmuxHost.shellSingleQuoted(name))")
        // Do not re-key local state here. tmux can reject a rename (for example
        // duplicate session name); `%session-changed` is the confirmation point.
        // Multiplexed mirrors never receive `%session-changed` (the shared stream's
        // event describes the hidden view session), so nudge a reconcile to observe
        // the confirmed rename instead.
        if isMultiplexed(mirror) {
            multiplexedViewsByHost[mirror.host.connectionHash]?.requestReconcile()
        }
    }

    /// Tmux confirmed that a mirrored session's name changed. This is the single
    /// place that re-keys controller dictionaries keyed by host+session name.
    func handleMirrorSessionNameChanged(
        mirror: RemoteTmuxSessionMirror,
        oldName: String,
        newName: String
    ) {
        guard let safeName = RemoteTmuxHost.controlModeLineSafeName(newName),
              oldName != safeName else {
            return
        }
        let host = mirror.host
        let oldKey = Self.connectionKey(host: host, sessionName: oldName)
        let newKey = Self.connectionKey(host: host, sessionName: safeName)
        if let existing = sessionMirrors[newKey], existing !== mirror { return }
        if let existing = connectionsByHostSession[newKey], existing !== mirror.connection { return }

        mirror.setSessionName(safeName)
        mirror.connection.setSessionName(safeName)
        // Reverse of the cmux→tmux rename push: a remote `rename-session` (or an
        // automatic session rename) re-titles the mirror's sidebar workspace.
        // This updates the workspace title directly (no `rename-session`
        // feedback); see `applySessionNameToWorkspaceTitle`.
        mirror.applySessionNameToWorkspaceTitle(safeName)

        if oldKey != newKey {
            if let entry = removeSessionMirror(forKey: oldKey) {
                insertSessionMirror(entry, forKey: newKey)
            } else if let currentKey = sessionMirrors.first(where: { $0.value === mirror })?.key {
                _ = removeSessionMirror(forKey: currentKey)
                insertSessionMirror(mirror, forKey: newKey)
            }

        }
    }

    /// A split was requested from a mirrored multi-pane surface → propagate to
    /// tmux `split-window`. The new pane arrives via the resulting
    /// `%layout-change`. Returns `true` if `surfaceId` is a mirror pane (the
    /// caller suppresses the local split).
    func handleMirrorSplitRequested(
        surfaceId: UUID,
        vertical: Bool,
        focusIntent: RemoteTmuxSplitFocusIntent
    ) -> Bool {
        for sessionMirror in sessionMirrors.values {
            if let match = sessionMirror.windowMirror(forSurfaceId: surfaceId) {
                return match.mirror.requestSplit(
                    fromPane: match.tmuxPaneId,
                    vertical: vertical,
                    focusIntent: focusIntent
                )
            }
        }
        return false
    }

    /// Whether `surfaceId` is a pane of a mirrored multi-pane tmux window (used
    /// to keep the context-menu Split items enabled for mirror panes).
    func isMirrorPaneSurface(_ surfaceId: UUID) -> Bool {
        for sessionMirror in sessionMirrors.values {
            if sessionMirror.windowMirror(forSurfaceId: surfaceId) != nil { return true }
        }
        return false
    }

    /// If `surfaceId` is a remote-tmux mirror pane, delivers `text` to that pane as
    /// a tmux paste (`paste-buffer -p`, bracketed iff the real pane has
    /// bracketed-paste mode on) and returns `true`. Lets a pasted/dropped image
    /// path be recognized by the remote app (e.g. claude → `[Image #N]`) instead of
    /// arriving as plain `send-keys`. Only single-line `text` is routed (covers
    /// file/image paths); callers fall back to their normal insertion for empty or
    /// multi-line text, which can't be carried safely on a one-line control command.
    func pasteIntoMirror(surfaceId: UUID, text: String) -> Bool {
        // Inspect unicodeScalars rather than Character: Swift merges CRLF ("\r\n")
        // into a single Character grapheme cluster that equals neither "\r" nor "\n".
        guard !text.isEmpty,
              !text.unicodeScalars.contains(where: { $0 == "\n" || $0 == "\r" || $0 == "\0" }) else {
            return false
        }
        guard let target = pasteTarget(forSurfaceId: surfaceId) else { return false }
        return target.connection.pastePane(paneId: target.paneId, text: text)
    }

    /// The live control connection + tmux pane id behind a remote-tmux
    /// session-mirror surface, or `nil`.
    private func pasteTarget(forSurfaceId surfaceId: UUID)
        -> (connection: any RemoteTmuxSessionSource, paneId: Int)?
    {
        for sessionMirror in sessionMirrors.values where sessionMirror.connection.connectionState == .connected {
            if let paneId = sessionMirror.paneId(forSurfaceId: surfaceId) {
                return (sessionMirror.connection, paneId)
            }
        }
        return nil
    }

    /// The SSH upload target for a remote-tmux session-mirror surface, or `nil` if
    /// `surfaceId` isn't one. Lets the image-paste path upload a pasted screenshot
    /// to the remote tmux host (and insert the remote path) instead of an
    /// unreadable macOS-local one.
    func remoteUploadTarget(forSurfaceId surfaceId: UUID) -> TerminalRemoteUploadTarget? {
        for sessionMirror in sessionMirrors.values
        where !sessionMirror.connection.exited && sessionMirror.ownsSurface(surfaceId) {
            return .detectedSSH(sessionMirror.host.detectedSSHSession())
        }
        return nil
    }

    /// A mirrored window's tab was renamed → `rename-window` on the remote.
    func handleMirrorWindowRenamed(workspaceId: UUID, panelId: UUID, title: String?) {
        guard let name = RemoteTmuxHost.controlModeCommandName(title),
              let mirror = sessionMirrors.values.first(where: { $0.mirroredWorkspaceId == workspaceId }),
              mirror.connection.connectionState == .connected,
              let windowId = mirror.windowId(forPanel: panelId) else { return }
        _ = mirror.connection.send("rename-window -t @\(windowId) \(RemoteTmuxHost.shellSingleQuoted(name))")
    }

    /// The live session mirror + tmux window id behind a mirrored window-tab, or
    /// `nil` when `panelId` isn't a mirrored window-tab of `workspaceId` with a
    /// live connection. Shared by the kill routing and the close-confirmation
    /// check so the two can never disagree about which tabs route remotely.
    private func mirrorWindowTarget(workspaceId: UUID, panelId: UUID)
        -> (mirror: RemoteTmuxSessionMirror, windowId: Int)?
    {
        guard let mirror = sessionMirrors.values.first(where: { $0.mirroredWorkspaceId == workspaceId }),
              let windowId = mirror.windowId(forPanel: panelId) else { return nil }
        return (mirror, windowId)
    }

    /// Whether the panel is currently a tmux window tab in a mirrored workspace.
    /// This lets non-interactive socket close paths route or reject before they
    /// mark the tab as a forced local close.
    func isMirrorWindowTab(workspaceId: UUID, panelId: UUID) -> Bool {
        mirrorWindowTarget(workspaceId: workspaceId, panelId: panelId) != nil
    }

    /// A tab close was requested in a mirrored workspace → kill that tmux window
    /// on the remote. The local tab is removed when tmux reports
    /// `%unlinked-window-close`, so the caller should VETO the local close.
    ///
    /// - Returns: `true` if routed to the remote (caller vetoes the local close);
    ///   `false` if there is no live mirror/connection or the panel isn't a
    ///   mirrored window (caller proceeds with the normal local close).
    func handleMirrorTabCloseRequested(workspaceId: UUID, panelId: UUID) -> Bool {
        guard let target = mirrorWindowTarget(workspaceId: workspaceId, panelId: panelId),
              target.mirror.connection.connectionState == .connected else { return false }
        return target.mirror.connection.send("kill-window -t @\(target.windowId)")
    }

    /// ``MirrorTabActivity`` from the subscription-fed cache (≤~1s stale).
    private func mirrorTabActivityFromCache(
        target: (mirror: RemoteTmuxSessionMirror, windowId: Int)
    ) -> MirrorTabActivity {
        let connection = target.mirror.connection
        let order = connection.windowsByID[target.windowId]?.paneIDsInOrder ?? []
        var states: [Int: RemoteTmuxControlConnection.PaneForegroundState] = [:]
        for paneId in order {
            states[paneId] = connection.paneForegroundStates[paneId]
        }
        return Self.mirrorTabActivity(
            states: states, paneOrder: order,
            activePaneId: connection.activePaneByWindow[target.windowId]
        )
    }

    /// The cached activity answer for a mirrored window-tab, or `nil` when
    /// `panelId` isn't a live mirrored window-tab. Used where a round trip
    /// isn't warranted (the always-warn dialog path).
    func cachedMirrorTabActivity(workspaceId: UUID, panelId: UUID) -> MirrorTabActivity? {
        guard let target = mirrorWindowTarget(workspaceId: workspaceId, panelId: panelId) else { return nil }
        return mirrorTabActivityFromCache(target: target)
    }

    /// Live, close-time variant of ``cachedMirrorTabActivity(workspaceId:panelId:)``:
    /// asks tmux NOW (one round trip) instead of trusting the subscription cache,
    /// which tmux only refreshes about once a second — so a command started right
    /// before ⌘W still gets its confirmation, with the fresh command name for the
    /// dialog. Falls back to the cached answer when the query can't run (link
    /// down, reconnecting, target gone). `completion` runs exactly once, on the
    /// main actor.
    func queryMirrorTabActivity(
        workspaceId: UUID, panelId: UUID, completion: @escaping (MirrorTabActivity) -> Void
    ) {
        guard let target = mirrorWindowTarget(workspaceId: workspaceId, panelId: panelId) else {
            completion(MirrorTabActivity(hasActiveCommand: false, activeCommandName: nil))
            return
        }
        // Strong captures: the controller is app-lifetime and the completion
        // fires exactly once (flushed on stream resets), so nothing can leak.
        target.mirror.connection.queryWindowActivity(windowId: target.windowId) { states in
            if let states {
                let connection = target.mirror.connection
                completion(Self.mirrorTabActivity(
                    states: states,
                    paneOrder: connection.windowsByID[target.windowId]?.paneIDsInOrder
                        ?? Array(states.keys).sorted(),
                    activePaneId: connection.activePaneByWindow[target.windowId]
                ))
            } else {
                completion(self.mirrorTabActivityFromCache(target: target))
            }
        }
    }

    /// The remote tmux session ended FOR GOOD (its last window was killed, it was
    /// killed out-of-band, or a reconnect found it gone) — remove the mirror +
    /// connection and close the now-dead workspace. Never
    /// issues a kill (the session is already gone). A transient transport loss does
    /// NOT reach here — the connection reconnects instead. Deliberate detach uses
    /// the same local teardown because it also removes the mirror while preserving
    /// the remote tmux session (#7364).
    func handleSessionEndedRemotely(
        host: RemoteTmuxHost,
        sessionName: String,
        workspaceId: UUID
    ) {
        tearDownMirrorAndCloseWorkspace(host: host, sessionName: sessionName, workspaceId: workspaceId, reason: .sessionEnded)
    }

    /// Removes a mirror + its control connection, then closes the local workspace.
    /// A genuine remote end may instead honor a pending keep-workspace-open intent;
    /// deliberate detach is authoritative and always removes the mirror workspace.
    private func tearDownMirrorAndCloseWorkspace(
        host: RemoteTmuxHost,
        sessionName: String,
        workspaceId: UUID,
        reason: RemoteTmuxMirrorTeardownReason
    ) {
        let key = Self.connectionKey(host: host, sessionName: sessionName)
        // Multiplexed teardown: release the channel only. The shared stream and
        // ControlMaster belong to the host's view — tearing them down here would
        // kill every sibling session's mirror — and an explicit detach must record
        // the intent so the reconcile excludes the session instead of re-creating it.
        if let mirror = sessionMirrors[key], isMultiplexed(mirror) {
            if reason == .explicitDetach { mirror.connection.endSession(kill: false) }
            teardownMultiplexedMirror(key: key)
            if !hostHasLiveMirror(host) { stopMultiplexedHost(host: host) }
            closeDeadMirrorWorkspace(mirror.mirroredWorkspace)
            return
        }
        let mirrorWorkspace = sessionMirrors[key]?.mirroredWorkspace
        if let mirror = removeSessionMirror(forKey: key) {
            mirror.detachObserver()
        }
        // Safe for every reason: a session that already ended leaves the stream past `.connected`,
        // so this degrades to the plain teardown and only a live client is asked to detach.
        removeCachedConnection(forKey: key)?.detachThenStop()
        let hostHasOtherMirrors = sessionMirrors.values.contains(where: { $0.host.connectionHash == host.connectionHash })
        if !hostHasOtherMirrors {
            releaseLoginOfferIfHostHasNoMirrors(host: host)
            let hostHasOtherConnections = connectionsByHostSession.values
                .contains { $0.host.connectionHash == host.connectionHash }
            if !hostHasOtherConnections {
                transportRegistry.remove(connectionHash: host.connectionHash)
                RemoteTmuxSSHTransport.spawnControlMasterExit(host: host)
            }
        }
        #if DEBUG
        cmuxDebugLog(
            "remote-tmux: teardown hostHasOtherMirrors=\(hostHasOtherMirrors)"
        )
        #endif
        if reason == .sessionEnded,
           (mirrorWorkspace ?? AppDelegate.shared?.tabManagerFor(tabId: workspaceId)?
            .tabs.first(where: { $0.id == workspaceId }))?
            .handleRemoteTmuxSessionEndedKeepingWorkspaceOpenIfNeeded() == true { return }
        let manager = mirrorWorkspace?.owningTabManager ?? AppDelegate.shared?.tabManagerFor(tabId: workspaceId)
        let workspace = mirrorWorkspace ?? manager?.tabs.first(where: { $0.id == workspaceId })
        if let manager, let workspace {
            switch reason {
            case .sessionEnded:
                // Preserve a usable owning window when the remote disappears.
                // The replacement is local and must not inherit the remote path.
                if manager.tabs.count == 1 {
                    guard manager.acquireOptionalWorkspaceIfActive({
                        manager.addWorkspaceIfActive(inheritWorkingDirectory: false, select: false)
                    }) != nil else {
                        return
                    }
                }
                manager.closeWorkspace(workspace)
            case .explicitDetach:
                // Detach is authoritative even for a pinned final mirror. Closing
                // its owning window avoids stranding a blank `--new-window` shell.
                _ = manager.closeWorkspaceNonInteractively(workspace, allowPinned: true)
            }
        }
    }

    /// Detaches any session mirrors whose workspace is in a closing window.
    /// Window close = detach + preserve remote (no kill); pane surfaces are torn
    /// down via `detachObserver`.
    func handleWindowWorkspacesClosed(workspaceIds: [UUID]) {
        let ids = Set(workspaceIds)
        // A login cmux opened can be in a different window from the mirror it exists for, so a
        // window close is a decline for every login it takes with it. Without this, closing the
        // login's window leaves that host parked with retrying stopped and no waiter, and the
        // mirror in the other window stays frozen until cmux restarts — the per-workspace close
        // path handles only its own window's tabs.
        for workspaceId in ids {
            noteLoginWorkspaceClosed(workspaceId: workspaceId)
        }
        var affectedHosts: [String: RemoteTmuxHost] = [:]
        for (key, mirror) in sessionMirrors {
            guard let workspaceId = mirror.mirroredWorkspaceId, ids.contains(workspaceId) else { continue }
            affectedHosts[mirror.host.connectionHash] = mirror.host
            mirror.connection.endSession(kill: false)
            mirror.detachObserver()
            _ = removeSessionMirror(forKey: key)
            // Multiplexed mirrors have a channel, not a cached connection — release
            // it so the shared stream's observer slot doesn't leak.
            if let channel = channelsByHostSession.removeValue(forKey: key) {
                channel.releaseMirror()
            } else {
                removeCachedConnection(forKey: key)?.stop()
            }
        }
        // Stop the shared view for any affected host whose sessions all closed (its
        // channels aren't cached connections, so the master-teardown loop below
        // can't see it).
        for (hash, host) in affectedHosts
        where multiplexedViewsByHost[hash] != nil && !hostHasLiveMirror(host) {
            stopMultiplexedHost(host: host)
        }
        // For any host left with no live mirror or connection, close its shared SSH
        // ControlMaster now — the last-session teardown paths already do this, and
        // a window close must too or the master lingers for the full
        // ControlPersist window.
        for (_, host) in affectedHosts {
            releaseLoginOfferIfHostHasNoMirrors(host: host)
        }
        for (hash, host) in affectedHosts {
            let stillUsed = sessionMirrors.values.contains { $0.host.connectionHash == hash }
                || connectionsByHostSession.values.contains { $0.host.connectionHash == hash }
            if !stillUsed {
                transportRegistry.remove(connectionHash: hash)
                RemoteTmuxSSHTransport.spawnControlMasterExit(host: host)
            }
        }
    }

    /// Marks a window's impending close as a tab/session close (kill on commit, not detach).
    func markKillSessionsOnWindowClose(windowId: UUID) { windowRegistry.markKillSessionsOnClose(windowId: windowId) }

    /// Consumes a window's kill-on-close marker; `true` when the committed close should
    /// kill its remote session(s). Also clears it on a close veto.
    @discardableResult
    func consumeKillSessionsOnWindowClose(windowId: UUID) -> Bool { windowRegistry.consumeKillSessionsOnClose(windowId: windowId) }

    /// Window ids marked for kill-on-close — the app-quit deferral gate in `AppDelegate`.
    func windowsMarkedForKillOnClose() -> [UUID] { windowRegistry.windowsMarkedForKillOnClose() }

    /// App-quit path for a tab/session close of a remote window's LAST tab: tears down
    /// each marked window's mirror sessions on the MainActor, then AWAITS killing them
    /// (bounded by `timeout`) so the session is gone before cmux exits. No
    /// `spawnControlMasterExit` — the kill multiplexes over the live master (ControlPersist reaps it).
    func killMarkedSessionsBeforeTerminate(timeout: Duration = .seconds(3)) async {
        var jobs: [(transport: RemoteTmuxSSHTransport, target: String)] = []
        for windowId in windowRegistry.windowsMarkedForKillOnClose() {
            guard windowRegistry.consumeKillSessionsOnClose(windowId: windowId) else { continue }
            let closingWorkspaceIds = Set(
                AppDelegate.shared?.tabManagerForWindowTeardown(windowId: windowId)?.tabs.map(\.id) ?? []
            )
            // Multiplexer: kill every home session over the shared stream (a one-shot
            // ssh would be refused on a single-connection host), await the command
            // barrier so the kills land before quit continues, then stop the view.
            let multiplexedHosts = sessionMirrors.values
                .filter { isMultiplexed($0) && $0.mirroredWorkspaceId.map(closingWorkspaceIds.contains) == true }
                .map(\.host)
            var killedHosts = Set<String>()
            for host in multiplexedHosts where killedHosts.insert(host.connectionHash).inserted {
                // Kill ONLY the sessions whose mirrors are in the closing window — a
                // detached-kept-open or dragged-out session is work the user kept.
                let mirrors = sessionMirrors.filter { _, mirror in
                    isMultiplexed(mirror) && mirror.host.connectionHash == host.connectionHash
                        && mirror.mirroredWorkspaceId.map(closingWorkspaceIds.contains) == true
                }
                for (_, mirror) in mirrors { mirror.connection.endSession(kill: true) }
                if let view = multiplexedViewsByHost[host.connectionHash] {
                    await view.awaitCommandBarrier(timeout: timeout.asSeconds)
                }
                for (key, _) in mirrors { teardownMultiplexedMirror(key: key) }
                if !hostHasLiveMirror(host) { stopMultiplexedHost(host: host) }
            }
            let mirrorsInWindow = sessionMirrors.filter { _, mirror in
                mirror.mirroredWorkspaceId.map(closingWorkspaceIds.contains) == true
            }
            for (key, mirror) in mirrorsInWindow {
                let host = mirror.host
                _ = removeSessionMirror(forKey: key)
                mirror.detachObserver()
                detach(host: host, sessionName: mirror.sessionName)  // removes the connection too
                jobs.append((transport(for: host), mirror.connection.sessionId.map { "$\($0)" } ?? mirror.sessionName))
                if !sessionMirrors.values.contains(where: { $0.host.connectionHash == host.connectionHash }),
                   !connectionsByHostSession.values.contains(where: { $0.host.connectionHash == host.connectionHash }) {
                    transportRegistry.remove(connectionHash: host.connectionHash)
                }
            }
        }
        await RemoteTmuxSSHTransport.killSessions(jobs, timeout: timeout)
    }

    func detachMirrorWorkspaceKeptOpenLocally(workspaceId: UUID) {
        guard let entry = sessionMirrors.first(where: { $0.value.mirroredWorkspaceId == workspaceId }) else { return }
        let host = entry.value.host
        if isMultiplexed(entry.value) {
            entry.value.connection.endSession(kill: false)
            teardownMultiplexedMirror(key: entry.key)
            // The remote session stays alive and stays published by the view —
            // record the detach intent (via endSession) so the next reconcile
            // excludes it instead of re-mirroring what the user detached.
            if !hostHasLiveMirror(host) { stopMultiplexedHost(host: host) }
            return
        }
        _ = removeSessionMirror(forKey: entry.key)
        entry.value.detachObserver()
        removeCachedConnection(forKey: entry.key)?.detachThenStop()
        let hostHasOtherMirrors = sessionMirrors.values.contains { $0.host.connectionHash == host.connectionHash }
        if !hostHasOtherMirrors, !connectionsByHostSession.values.contains(where: { $0.host.connectionHash == host.connectionHash }) { transportRegistry.remove(connectionHash: host.connectionHash); RemoteTmuxSSHTransport.spawnControlMasterExit(host: host) }
        releaseLoginOfferIfHostHasNoMirrors(host: host)
    }

    /// User-initiated mirrored workspace close detaches locally and kills the remote session.
    func handleWorkspaceClosed(workspaceId: UUID) {
        guard let entry = sessionMirrors.first(where: { $0.value.mirroredWorkspaceId == workspaceId })
        else { return }
        let mirror = entry.value
        let host = mirror.host
        let sessionName = mirror.sessionName
        // Multiplexer: kill over the shared view stream (a one-shot ssh would be
        // refused on a single-connection host) and let the reconcile confirm.
        // Remove the mirror + channel NOW (matches GA), and — via the channel's
        // end-session intent — mark the session pending-kill so the next reconcile
        // won't re-surface a workspace for it (the session is still published until
        // tmux confirms the kill) and retries the kill if this send is dropped. Do
        // NOT stop the view here: the reconcile drives last-session teardown.
        if isMultiplexed(mirror) {
            mirror.connection.endSession(kill: true)
            teardownMultiplexedMirror(key: entry.key)
            return
        }
        // Kill by the stable session id when known, so a prior rename-session
        // can't leave us targeting a stale name. If the control client already
        // ended (for example after deliberate detach), closing leftover local
        // chrome must not kill the remote session (#7364).
        let killTarget = Self.workspaceCloseKillTarget(
            connectionExited: mirror.connection.exited,
            sessionId: mirror.connection.sessionId,
            sessionName: sessionName
        )
        _ = removeSessionMirror(forKey: entry.key)
        mirror.detachObserver()
        detach(host: host, sessionName: sessionName)
        let isLastSession = !sessionMirrors.values.contains(where: { $0.host.connectionHash == host.connectionHash })
        if isLastSession {
            releaseLoginOfferIfHostHasNoMirrors(host: host)
        }
        let transport = transport(for: host)
        if isLastSession {
            // Drop the transport so a later re-attach builds a fresh one instead of
            // reusing this soon-to-be-dead master.
            transportRegistry.remove(connectionHash: host.connectionHash)
        }
        Task {
            if let killTarget {
                _ = try? await transport.runTmux(["kill-session", "-t", killTarget])
            }
            // Close the master only after any kill-session attempt has used it;
            // `ssh -O exit` first would tear the connection down before the
            // session dies. The no-kill detach cleanup still exits the master here.
            if isLastSession {
                // …and only if no reattach reclaimed this endpoint during the kill
                // round-trip (a concurrent `cmux ssh-tmux` rebuilds on the same
                // ControlPath); this Task is @MainActor so check + exit is atomic.
                let reclaimed = transportRegistry.contains(connectionHash: host.connectionHash)
                    || sessionMirrors.values.contains { $0.host.connectionHash == host.connectionHash }
                    || connectionsByHostSession.values.contains { $0.host.connectionHash == host.connectionHash }
                if !reclaimed {
                    RemoteTmuxSSHTransport.spawnControlMasterExit(host: host)
                }
            }
        }
    }

    /// Returns the control connection for a host+session, if attached.
    func connection(host: RemoteTmuxHost, sessionName: String) -> RemoteTmuxControlConnection? { connectionsByHostSession[Self.connectionKey(host: host, sessionName: sessionName)] }
    func sessionMirror(host: RemoteTmuxHost, sessionName: String) -> RemoteTmuxSessionMirror? { sessionMirrors[Self.connectionKey(host: host, sessionName: sessionName)] }

    func sessionMirror(workspaceId: UUID) -> RemoteTmuxSessionMirror? {
        sessionMirrors.values.first { $0.mirroredWorkspaceId == workspaceId }
    }
    /// Detaches a control client and removes its mirror workspace while leaving
    /// the remote session alive (#7364). Internal callers that already removed the
    /// mirror keep the low-level stop-only path, preserving their kill semantics.
    func detach(host: RemoteTmuxHost, sessionName: String) {
        let key = Self.connectionKey(host: host, sessionName: sessionName)
        if let workspaceId = sessionMirrors[key]?.mirroredWorkspaceId {
            tearDownMirrorAndCloseWorkspace(host: host, sessionName: sessionName, workspaceId: workspaceId, reason: .explicitDetach)
            return
        }
        if let mirror = removeSessionMirror(forKey: key) {
            mirror.detachObserver()
            removeCachedConnection(forKey: key)?.detachThenStop()
            let hostHasOtherMirrors = sessionMirrors.values.contains { $0.host.connectionHash == host.connectionHash }
            if !hostHasOtherMirrors,
               !connectionsByHostSession.values.contains(where: { $0.host.connectionHash == host.connectionHash }) {
                transportRegistry.remove(connectionHash: host.connectionHash)
                RemoteTmuxSSHTransport.spawnControlMasterExit(host: host)
            }
            return
        }
        removeCachedConnection(forKey: key)?.detachThenStop()
    }

    /// `DisableRemoteConnections` (MDM): detaches every control client and
    /// closes each mirror workspace it drove, then exits the shared SSH
    /// masters through ``detachAll()``. Remote tmux sessions stay alive on
    /// their hosts; only cmux's connections to them end.
    func detachAllForManagedPolicy() {
        for mirror in Array(sessionMirrors.values) {
            detach(host: mirror.host, sessionName: mirror.sessionName)
        }
        detachAll()
    }

    /// Detaches every control connection on app quit and closes the shared SSH
    /// ControlMasters, so quitting cmux closes the ssh connections it opened (the
    /// CLI's `ssh -f` left them persistent). Does NOT kill any remote tmux
    /// server/session — only the local control clients and masters.
    /// Every mirror that owes tmux a goodbye, in the order the app is about to lose them.
    var connectionsOwingDeliberateDetach: [RemoteTmuxControlConnection] {
        let views = multiplexedViewsByHost.values.compactMap(\.connection)
        return (views + Array(connectionsByHostSession.values)).filter(\.owesDeliberateDetach)
    }

    /// Detaches every mirror and waits for tmux to acknowledge, before anything is torn down.
    ///
    /// Called from the app's deferred-termination phase, which exists precisely so work like
    /// this can finish. Doing it inside `detachAll()` cannot work: that function goes on to stop
    /// the transports, and a detach the transport never forwarded dies with it — the app exits,
    /// the remote half keeps the tmux client, and its per-window size claims pin those windows
    /// for every other client until someone notices and kills it by hand.
    ///
    /// One deadline covers the whole set rather than one each, so a single wedged mirror cannot
    /// multiply the wait.
    func detachAllAwaitingExit(timeout: TimeInterval = 2.0) async {
        let owing = connectionsOwingDeliberateDetach
        guard !owing.isEmpty else { return }
        Self.logger.info("terminate: detaching \(owing.count, privacy: .public) mirror(s) before exit")
        await withTaskGroup(of: Void.self) { group in
            for connection in owing {
                group.addTask { @MainActor in await connection.detachAwaitingExit(timeout: timeout) }
            }
            await group.waitForAll()
        }
    }

    func detachAll() {
        // No waiter may outlive the mirrors it was waiting for.
        for key in Array(authWaitTasks.keys) { cancelAuthWait(host: key) }
        // Stop every shared view stream first — their channels aren't cached
        // connections, so the loop below can't see them.
        for host in multiplexedViewsByHost.values.map(\.host) { stopMultiplexedHost(host: host) }
        let connections = Array(connectionsByHostSession.keys).compactMap { removeCachedConnection(forKey: $0) }
        for connection in connections { connection.stop() }
        // Fire-and-forget `ssh -O exit` per endpoint: it hits the local control
        // socket and runs independently of cmux, so the masters are torn down even as
        // the app exits — no lingering ssh after quit. Collect endpoints from BOTH
        // transports AND control connections (the remote.tmux.attach path opens a
        // ControlPersist master via the connection without ever creating a transport),
        // deduped by connectionHash.
        var hostsByHash: [String: RemoteTmuxHost] = [:]
        for connection in connections { hostsByHash[connection.host.connectionHash] = connection.host }
        for host in transportRegistry.allHosts() { hostsByHash[host.connectionHash] = host }
        transportRegistry.removeAll()
        for host in hostsByHash.values { RemoteTmuxSSHTransport.spawnControlMasterExit(host: host) }
    }

    /// The dictionary key for a control connection / session mirror, scoped to the
    /// full SSH connection identity (``RemoteTmuxHost/connectionHash`` — destination
    /// + port + identity), so the same destination reached on a different port or
    /// with a different identity file never aliases onto another endpoint's
    /// connection.
    static func connectionKey(host: RemoteTmuxHost, sessionName: String) -> String {
        "\(host.connectionHash)\u{1}\(sessionName)"
    }
}

@MainActor
final class RemoteTmuxWeakTabManager {
    weak var value: TabManager?

    init(_ value: TabManager) {
        self.value = value
    }
}


/// Observable snapshot of the workspaces currently represented by remote-tmux mirrors.
/// The controller updates it through insert/remove helpers as mirrors are admitted or
/// detached, so consumers can invalidate without scanning the mirror dictionary.
@MainActor
@Observable
final class RemoteTmuxMirrorMembership {
    private(set) var workspaceIDs: Set<UUID> = []
    private var workspaceIDsByMirror: [ObjectIdentifier: UUID] = [:]
    private var hostsByWorkspaceID: [UUID: RemoteTmuxHost] = [:]

    func insert(_ mirror: RemoteTmuxSessionMirror) {
        if let id = mirror.mirroredWorkspaceId {
            workspaceIDsByMirror[ObjectIdentifier(mirror)] = id
            workspaceIDs.insert(id)
            hostsByWorkspaceID[id] = mirror.host
        }
    }

    func remove(_ mirror: RemoteTmuxSessionMirror) {
        if let id = workspaceIDsByMirror.removeValue(forKey: ObjectIdentifier(mirror))
            ?? mirror.mirroredWorkspaceId {
            workspaceIDs.remove(id)
            hostsByWorkspaceID.removeValue(forKey: id)
        }
    }

    func replace(old: RemoteTmuxSessionMirror?, with new: RemoteTmuxSessionMirror) {
        if let old { remove(old) }
        insert(new)
    }

    func host(for workspaceID: UUID) -> RemoteTmuxHost? {
        hostsByWorkspaceID[workspaceID]
    }
}

/// A control attach ran past its deadline; see
/// ``RemoteTmuxController/attachControlStreamWhenReady(host:sessionName:createIfMissing:deadline:clock:)``.
struct RemoteTmuxAttachDeadlineExceeded: Error {
    let deadline: Duration
}
