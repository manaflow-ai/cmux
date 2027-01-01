import CmuxNextAgentPane
public import CmuxNextDaemon
public import CmuxNextHostedChief
public import Foundation
public import Observation
import os

/// The owner of Home's conversations: the cmux-tui daemon session of the
/// Chief home (`ChiefHome.session`, state in `ChiefHome.daemonStateDirectory`),
/// this build's own (one Chief per build; plans/cmux-next/home-state-ownership.md).
/// It is the single writer of the Chief conversation; the OptChat log is
/// written only by the one brain host of the same home, which catches up
/// from this owner after any stop, so the visible chat and the Chief's memory
/// stay one history across launches of this build.
///
/// A build's own daemon (its tag's session) still owns its workspaces,
/// terminals and the Home workspace's tabs; a conversation tab there points
/// at a conversation of this owner by id.
///
/// The owner process is detached and outlives the app; the next launch
/// ensures it and attaches. It is never handed off to the connecting
/// binary only for being another build (an older build that still shares
/// NIGHTLY's home would restart it in turn). One whose executable an update
/// deleted is no live build's own: it is handed off to this build once it is
/// idle (`restartIfReplaced`, ChiefConversationOwner+Update.swift). Only
/// `local-conversations-v1` is required of it.
@Observable @MainActor
public final class ChiefConversationOwner {
    public let home: ChiefHome
    /// The live connection, nil while connecting or disconnected.
    public private(set) var connection: DaemonConnection?
    public private(set) var identity: DaemonIdentity?
    /// NIGHTLY's one-time backup of its shared home (`ChiefAdoption`), taken before the owner
    /// starts; nil until it ran or when it failed (the old Chief import waits for a later launch).
    public private(set) var adoption: ChiefAdoption.Outcome?
    /// Why the owner is not connected, for `debug.home`.
    public private(set) var lastError: String?
    /// The handshake's refusal of the owner's build (too old, another protocol): nil while it has
    /// not answered yet, for a timeout or a closed socket, and once it connects. Home says the
    /// daemon is too old only then, never while it is still connecting.
    public private(set) var refusal: DaemonCompatibility?
    /// Runs once on the first connection, before the connection is
    /// published (the move of the old per-tag Chiefs). It never holds the
    /// owner back: Home's availability does not wait for the move.
    @ObservationIgnored public var prepare: (@concurrent @Sendable (DaemonConnection) async -> Void)?
    /// Conversation events (`conversation-changed`, `conversation-typing`, the Home row events).
    @ObservationIgnored public var onEvent: ((DaemonEvent) -> Void)?
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private let wake = RetryWake(owner: "ChiefConversationOwner")
    @ObservationIgnored private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "home")

    public init(home: ChiefHome) {
        self.home = home
    }

    /// The owner's process environment: the app's, plus the brain host's
    /// tools socket, so `chief.engine.*` and `chief.stop` reach this home's
    /// brain (cmux-tui forwards them there, as chief-inspect), and the
    /// values the owner needs to run the other Chiefs' brains
    /// (`brainsValue`). An owner that another build already started keeps
    /// its environment until it restarts.
    ///
    /// Off the main actor, when preparing a possible spawn (``start(bundle:environment:)``):
    /// `brainsValue` resolves acpmux, whose team-signature check reads the whole executable (2.86 s
    /// on the main thread at launch, cmuxterm-hq#6338). A refused acpmux still gives no `acpmux_bin`.
    @concurrent nonisolated static func ownerEnvironment(home: ChiefHome, process: [String: String],
                                                         resources: URL?, debugTunablesFile: URL? = nil) async -> [String: String] {
        ownerEnvironment(home: home, process: process, brains: await timedBrainsValue(home: home, process: process, resources: resources),
                         debugTunablesFile: debugTunablesFile)
    }

    /// ``ownerEnvironment(home:process:resources:debugTunablesFile:)`` with `brains` already built (``OwnerEnvironmentPrefetch``).
    /// Preparing the environment does not mean the running owner adopted it.
    nonisolated static func ownerEnvironment(home: ChiefHome, process: [String: String], brains: String?,
                                             debugTunablesFile: URL? = nil) -> [String: String] {
        var environment = process
        environment["CMUX_TUI_CHIEF_TOOLS_SOCKET"] = home.muxHome.appendingPathComponent("optchat/tools.sock").path
        environment["CMUX_TUI_CHIEF_BRAINS"] = brains
        if let debugTunablesFile {
            environment["CMUX_NEXT_DEBUG_TUNABLES_FILE"] = debugTunablesFile.path
        } else {
            environment.removeValue(forKey: "CMUX_NEXT_DEBUG_TUNABLES_FILE")
        }
        return environment
    }

    /// `brainsValue` between two launch marks (`chief_owner.brains_start`, `chief_owner.brains_done`).
    @concurrent nonisolated static func timedBrainsValue(home: ChiefHome, process: [String: String],
                                                         resources: URL?) async -> String? {
        DaemonLaunchTimings.shared.mark("chief_owner.brains_start")
        let value = brainsValue(home: home, process: process, resources: resources)
        DaemonLaunchTimings.shared.mark("chief_owner.brains_done")
        return value
    }

    /// `start` ran and its connection loop runs (false: never started, or the launcher failed).
    public var isRunning: Bool { runTask != nil }

    public func supports(_ capability: String) -> Bool {
        connection != nil && identity?.supports(capability) == true
    }

    /// The owner's socket, once connected (the brain host's `--daemon-socket`).
    public func socketPath() async -> String? {
        await connection?.endpoint?.socketPath
    }

    /// Ensures the owner and keeps a connection to it. Idempotent.
    public func start(bundle: Bundle = .main, environment: [String: String] = ProcessInfo.processInfo.environment,
                      debugTunablesFile: URL? = nil) {
        guard runTask == nil else { return }
        let launcher: DaemonLauncher
        let ownerHome = home
        let resources = bundle.resourceURL
        // The environment's slow part runs beside the adoptions below, not after them (see the type).
        let prefetch = OwnerEnvironmentPrefetch {
            await Self.timedBrainsValue(home: ownerHome, process: environment, resources: resources)
        }
        do {
            launcher = try DaemonLauncher.forChief(session: home.session, stateDirectory: home.daemonStateDirectory,
                                                   bundle: bundle, processEnvironment: environment,
                                                   ownerStarted: { result in
                                                       await Self.recordBuildSpace(home: ownerHome, environment: environment,
                                                                                   pid: result.pid, generation: result.generation,
                                                                                   debugTunablesFile: debugTunablesFile)
                                                   },
                                                   ownerEnvironment: {
                                                       Self.ownerEnvironment(home: ownerHome, process: environment,
                                                                             brains: await prefetch.value(),
                                                                             debugTunablesFile: debugTunablesFile)
                                                   })
        } catch {
            lastError = String(describing: error)
            logger.error("chief owner: \(String(describing: error), privacy: .public)")
            return
        }
        // client-hello role main, with the install key the owner got at launch (an unsigned
        // build): the owner verifies this app, so it issues the page's gesture confirmations.
        let configuration = DaemonConnection.Configuration(
            clientName: "cmux-next-home",
            requiredCapabilities: [DaemonCapability.localConversations.rawValue],
            retryWake: wake,
            terminalEnvironment: nil,
            clientHello: ClientHelloIdentity(installKey: launcher.configuration.installKey))
        let provider = launcher.endpointProvider
        let wake = wake
        let logger = logger
        let home = home
        let build = bundle.bundleIdentifier ?? ChiefHome.nightlyBundleID
        // task-owner: lives as long as the app; one connection, reconnecting by itself
        runTask = Task { [weak self] in
            weak let weakSelf = self
            // NIGHTLY's backup before this app starts the owner (cx-is1kf.7); a running owner's
            // databases are copied with SQLite's online backup.
            // cmux NEXT's one-time adoption of its old homes ends before its owner starts (cx-is1kf.9).
            await prefetch.begin()
            await AcpmuxEnvironment.adoptBuildHomes()
            DaemonLaunchTimings.shared.mark("chief_owner.build_homes_adopted")
            let adoption = await ChiefAdoption.runOffMain(home: home, by: build, logger: logger)
            weakSelf?.adoption = adoption
            DaemonLaunchTimings.shared.mark("chief_owner.adoption")
            let connected = await DaemonStartup.shared.connect(wake: wake) {
                DaemonConnection(configuration: configuration, endpointProvider: provider)
            } onFailure: { error in
                logger.error("chief owner unavailable: \(error.description, privacy: .public)")
                await weakSelf?.noteFailure(error)
            }
            guard let (connection, identity) = connected else { return }
            guard let self, !Task.isCancelled else {
                await connection.close()
                return
            }
            // It answered as current: a refusal from an earlier try no longer holds while it gets ready below.
            self.noteHandshakeAccepted()
            DaemonLaunchTimings.shared.mark("chief_owner.connected")
            // Before anything uses the connection: an owner without this home's key (DEV only) restarts once while
            // idle; a busy one (a Chief turn, an open `cmux chief` chat, another app or page) on a later owner event.
            // An owner an update replaced hands off to this build first (its successor starts with the
            // install key too, so no second restart is needed).
            let checkOwner: @MainActor (DaemonIdentity) async -> RestartProbe? = { owner in
                if let replaced = await Self.restartIfReplaced(launcher: launcher, connection: connection,
                                                              identity: owner, logger: logger) {
                    return { await replaced.attempt() }
                }
                if let otherSpace = await Self.restartIfOtherSpace(home: home, environment: environment,
                                                                  debugTunablesFile: debugTunablesFile, launcher: launcher,
                                                                  connection: connection, identity: owner, logger: logger) {
                    return { await otherSpace.attempt() }
                }
                if let unverified = await Self.restartIfUnverified(home: home, launcher: launcher, connection: connection,
                                                                  identity: owner, logger: logger) {
                    return { await unverified.attempt() }
                }
                // Only a verified, current owner using the requested settings
                // can rearm a later repair. Never loop on a broken successor.
                if Self.mayRestartForInstallKey(home: home), !Task.isCancelled,
                   let current = await connection.identity, Self.sameProcess(current, owner) {
                    launcher.confirmChiefOwner(current)
                }
                return nil
            }
            let restart = await checkOwner(identity)
            DaemonLaunchTimings.shared.mark("chief_owner.restart_checked")
            if let prepare = self.prepare { await prepare(connection) }
            DaemonLaunchTimings.shared.mark("chief_owner.prepared")
            self.attach(connection, identity: identity)
            // Always attach immediately. A probe may need replies from this very event loop.
            // Each wake carries the latest owner, even if it supersedes a reconnect in the buffer.
            let (wakes, feed) = AsyncStream<DaemonIdentity>.makeStream(bufferingPolicy: .bufferingNewest(1))
            // task-owner: this run task finishes the feed and cancels the consumer when the connection ends.
            let monitor = Task {
                await Self.monitorRestarts(home: home, initial: identity, restart: restart, wakes: wakes, check: checkOwner)
            }
            var current = identity
            do {
                for try await envelope in connection.events {
                    switch envelope.event {
                    case .connected(let next, _):
                        current = next
                        feed.yield(next)
                    case .overflow:
                        feed.yield(current)
                    default:
                        if IdleOwnerRestart.mayEndBusy(envelope.event) { feed.yield(current) }
                    }
                    self.handle(envelope.event, connection: connection)
                }
            } catch {}
            feed.finish()
            monitor.cancel()
            self.connection = nil
        }
    }

    /// Quit, end sessions: the owner ends with the other sessions. The
    /// connection closes first-hand after the request, so its reconnect
    /// never starts the owner again; its conversations stay on disk.
    public func shutdownForEndSessions() async {
        runTask?.cancel()
        guard let connection, let identity else { return }
        self.connection = nil
        _ = try? await connection.request(ShutdownDaemonRequest(pid: identity.pid, generation: identity.generation))
        await connection.close()
    }

    func noteFailure(_ error: DaemonError) {
        lastError = error.description
        // A retry that times out after a refusal says nothing new about the build.
        if let refused = DaemonCompatibility(refusal: error) { refusal = refused }
    }

    /// The handshake succeeded: the owner's build is current, whatever an earlier try said.
    func noteHandshakeAccepted() {
        refusal = nil
    }

    private func attach(_ connection: DaemonConnection, identity: DaemonIdentity) {
        self.identity = identity
        self.connection = connection
        lastError = nil
        refusal = nil
        logger.info("chief owner \(identity.session, privacy: .public) (cmux-tui \(identity.version, privacy: .public)) for \(self.home.root.path, privacy: .public)")
    }

    private func handle(_ event: DaemonEvent, connection: DaemonConnection) {
        switch event {
        case .connected(let identity, _):
            attach(connection, identity: identity)
        case .disconnected(let reason):
            self.connection = nil
            lastError = reason
        case .conversationChanged, .conversationTyping, .conversationDraft, .conversationLive, .conversationRunChanged:
            onEvent?(event)
        case .unknown(let name, _) where HomeInboxSource.rowEvents.contains(name):
            onEvent?(event)
        default:
            break
        }
    }
}

extension ChiefConversationOwner: HostedChiefConversationOwning {
    public var homeSession: String { home.session }
    public var homeMuxHome: URL { home.muxHome }
}
