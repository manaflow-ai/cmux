import CmuxNextWakeups
import Foundation
import os
import CmuxNextCompat

/// What the app does with a running daemon of another build after an update
/// (plans/cmux-next/durable-sessions.md section 3).
public enum DaemonVersionDecision: Sendable, Equatable {
    /// Keep the running daemon; the reason is for the log.
    case keep(String)
    /// Hand off: the running daemon (`running` build id, or its commit) exits,
    /// keeping its terminal hosts, and a daemon of the bundled build (`bundled`)
    /// adopts them.
    case restart(running: String, bundled: String)
    /// The same handoff, after the bundled build premigrated the registry beside the running
    /// daemon (`server premigrate-registry`): the app attaches to the running daemon now, and
    /// the handoff runs on that connection once the premigration ends, however it ends.
    case handOffAfterPremigrate(running: String, bundled: String)
}

/// One launcher's handoff state: the bundled builds it already handed off
/// to (never twice, so a mismatched version string cannot loop), and the
/// daemon that is exiting for a handoff, which the next `ensure` waits out.
final class DaemonHandoffState: Sendable {
    private struct State {
        var handedOffTo: Set<String> = []
        var verifiedChief: (pid: Int32, generation: DaemonGeneration)?
        var chiefRepairs: Set<ChiefRepair> = []
        var exiting: Int32?
    }

    private let state = Mutex(State())
    private let enabled: Bool

    init(enabled: Bool = true) { self.enabled = enabled }

    enum ChiefRepair { case installKey, buildSpace }

    /// An unhealthy sequence of successors must never trigger a restart
    /// loop. A confirmed healthy owner ends that sequence. Reconnecting to
    /// that owner alone does not rearm a repair or spend a version handoff.
    func confirmChief(_ owner: DaemonIdentity) {
        state.withLock {
            if let good = $0.verifiedChief, good.pid == owner.pid, good.generation == owner.generation { return }
            $0.verifiedChief = (owner.pid, owner.generation)
            $0.chiefRepairs.removeAll()
        }
    }

    func beginChief(_ reason: ChiefRepair, owner: DaemonIdentity) -> Bool {
        enabled && state.withLock {
            guard $0.chiefRepairs.insert(reason).inserted else { return false }
            $0.exiting = owner.pid
            return true
        }
    }

    /// Records a handoff to `bundled` of the daemon `pid`; false when this
    /// launcher already handed off to that build.
    func begin(bundled: String, pid: Int32) -> Bool {
        enabled && state.withLock {
            guard $0.handedOffTo.insert(bundled).inserted else { return false }
            $0.exiting = pid
            return true
        }
    }

    /// Claims the one handoff to `bundled` without marking a daemon exiting, so connects go on
    /// reaching the running daemon until ``exit(pid:)``; false when it was already claimed.
    func reserve(bundled: String) -> Bool {
        enabled && state.withLock { $0.handedOffTo.insert(bundled).inserted }
    }

    /// The daemon `pid` is exiting for the handoff ``reserve(bundled:)`` claimed.
    func exit(pid: Int32) {
        state.withLock { $0.exiting = pid }
    }

    func cancel(pid: Int32) {
        state.withLock { if $0.exiting == pid { $0.exiting = nil } }
    }

    /// The daemon exiting for a handoff. It stays set until a connect saw
    /// it exit (`cancel`), so every connect waits it out, including the
    /// exiting daemon's own connection reconnecting at the same moment.
    var exiting: Int32? {
        state.withLock { $0.exiting }
    }
}

/// Waits for a process to exit through the kernel's exit event (no polling).
enum ProcessExit {
    /// One wait's once-only completion and its deadline task.
    private final class Once: Sendable {
        let done = Mutex(false)
        func first() -> Bool {
            done.withLock { flag in
                defer { flag = true }
                return !flag
            }
        }
    }

    /// True when `pid` exited within `timeout` (or was already gone).
    static func exitEvent(pid: Int32, within timeout: Duration, clock: any Clock<Duration>) async -> Bool {
        await withCheckedContinuation { continuation in
            let once = Once()
            let deadline = DemandTimer(owner: "daemon.handoff.exit", clock: clock)
            let queue = DispatchQueue(label: "com.cmuxterm.next.daemon.exit.\(pid)")
            nonisolated(unsafe) let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
            let finish: @Sendable (Bool) -> Void = { exited in
                guard once.first() else { return }
                source.cancel()
                deadline.cancel()
                continuation.resume(returning: exited)
            }
            // A bounded deadline, not synchronization: a daemon that does
            // not exit is left to `ensure`, which reports it.
            deadline.schedule(after: timeout) { finish(false) }
            source.setEventHandler { finish(true) }
            source.resume()
            // Registered before this check, so an exit between the two is
            // still seen; a process that is already gone gives no event.
            if kill(pid, 0) != 0 && errno == ESRCH { finish(true) }
        }
    }
}

extension DaemonLauncher {
    /// Whether the running owner is another build than the bundled binary. The build identity
    /// (`build_id`) decides when both sides have one: it is the stamped commit for a packaged build
    /// and the commit plus `-dirty.<hash>` for an unstamped one, so two builds of one commit with
    /// other edits differ. An owner older than `daemon-build-v1` has no identity, and the stamped
    /// commits decide. With neither, the owner is kept and the reason names the unknown side
    /// (`version_decision`, cmux-daemon-launch-core src/handoff.rs).
    public static func versionDecision(running: DaemonBuildStamp, bundled: DaemonBuildStamp?) -> DaemonVersionDecision {
        let stamp = { (stamp: DaemonBuildStamp) -> [String: Any] in
            ["commit": stamp.commit ?? NSNull(), "id": stamp.id ?? NSNull()]
        }
        let decision = DaemonLaunchRules.call("version_decision", [
            "running": stamp(running), "bundled": bundled.map(stamp) ?? NSNull(),
        ]) as? [String: Any]
        if let restart = decision?["restart"] as? [String: String], let from = restart["running"], let to = restart["bundled"] {
            return .restart(running: from, bundled: to)
        }
        return .keep(decision?["keep"] as? String ?? "no decision")
    }

    /// The launch decision for the local owner `identity`: ``versionDecision(running:bundled:)``,
    /// and a restart too when the owner is the bundled build but runs from an executable whose file
    /// is gone (`executableGone`: its `cli_path` has no file). Such an owner outlived the bundle it started from (a deleted or
    /// replaced copy of the app, such as a probe's per-run install): its build matches, so the
    /// version rule kept it, but every sibling it resolves at run time is gone with the bundle. Its
    /// app host is one (`cmux-app-host` beside its executable, cmux-tui-core `apps/host.rs`), so
    /// every apps request, the Cloud machine list among them, failed with "this daemon has no app
    /// host" until the person restarted the daemon by hand.
    public static func launchDecision(running identity: DaemonIdentity, bundled: DaemonBuildStamp?,
                                      executableGone: (DaemonIdentity) -> Bool = DaemonLauncher.runsGoneExecutable)
        -> DaemonVersionDecision {
        let decision = versionDecision(running: DaemonBuildStamp(identity: identity), bundled: bundled)
        guard case .keep = decision, let bundled, executableGone(identity) else { return decision }
        let running = DaemonBuildStamp(identity: identity)
        let from = running.id ?? running.commit ?? "unknown"
        let to = bundled.id ?? bundled.commit ?? "unknown"
        return .restart(running: "\(from) (executable gone)", bundled: to)
    }

    /// Whether the owner's own binary (`cli_path` in `identify`, the path it started from) has no
    /// file any more. False when the owner does not report one (older than `daemon-build-v1`).
    public static func runsGoneExecutable(_ identity: DaemonIdentity) -> Bool {
        guard let path = identity.cliPath else { return false }
        return !FileManager.checked.fileExists(atPath: path)
    }

    /// After an update the app finds the daemon an older app started: hand
    /// it off to the bundled build so the update reaches it. A bundled binary first premigrates the
    /// registry beside the running daemon, in the background: the call returns
    /// `.handOffAfterPremigrate` at once, the caller attaches to the running daemon, and the
    /// handoff runs on `connection` once the premigration ends. Terminals keep
    /// running: `shutdown-daemon` without `end_terminals` leaves every
    /// terminal host alive, the connection reconnects through this
    /// launcher's endpoint provider, which waits for the old daemon to exit
    /// and runs `server ensure` from the bundled binary, and the new daemon
    /// adopts the hosts. `bundled` overrides the bundled binary's own build
    /// (the app passes the one it read at launch; tests pass another build). `onHandoffEnd` hears
    /// whether a `.handOffAfterPremigrate` handoff was accepted, once it was asked.
    public func handOffIfStale(identity: DaemonIdentity, using connection: DaemonConnection,
                               bundled override: DaemonBuildStamp? = nil,
                               onHandoffEnd: (@Sendable (Bool) async -> Void)? = nil) async -> DaemonVersionDecision {
        let bundled: DaemonBuildStamp?
        if let override {
            bundled = override
        } else {
            bundled = try? await bundledBuild()
        }
        let decision = Self.launchDecision(running: identity, bundled: bundled)
        guard case .restart(let running, let target) = decision else { return decision }
        let logger = Logger(subsystem: "com.cmuxterm.next", category: "daemon")
        if configuration.binaryIsBundled {
            // One premigration and one handoff per bundled build (the reservation): a second
            // launch check while it runs does not start another.
            guard handoff.reserve(bundled: target) else { return .keep("already handed off to \(target)") }
            logger.info("daemon \(identity.pid) runs build \(running, privacy: .public); premigrating, then handing off to \(target, privacy: .public)")
            // task-owner: one per reserved bundled build; the command bounds itself (--max-seconds
            // default) and ProcessRunner's timeout backs it up
            Task.detached { [self] in
                // The bundled build folds what its first start would (a new agent roster version)
                // while this daemon serves the app.
                await premigrateRegistry(logger: logger)
                let handedOff = await requestHandoff(identity: identity, using: connection, reserved: true)
                await onHandoffEnd?(handedOff)
            }
            return .handOffAfterPremigrate(running: running, bundled: target)
        }
        guard handoff.begin(bundled: target, pid: identity.pid) else {
            return .keep("already handed off to \(target)")
        }
        logger.info("daemon \(identity.pid) runs build \(running, privacy: .public); handing off to \(target, privacy: .public)")
        // Quiet (DaemonConnection.quietHandoff): no request of this connection is cut.
        let handoff = handoff
        return await connection.quietHandoff({ () async -> DaemonVersionDecision in
            do {
                let reply = try await connection.request(
                    ShutdownDaemonRequest(pid: identity.pid, generation: identity.generation))
                guard reply.accepted != false else {
                    handoff.cancel(pid: identity.pid)
                    return .keep("the daemon refused the handoff")
                }
            } catch {
                handoff.cancel(pid: identity.pid)
                return .keep("handoff request failed: \(error)")
            }
            return decision
        }, accepted: { $0 == decision })
    }

    /// Thin call site: `server premigrate-registry` of the bundled binary on this launcher's
    /// session decides what to fold and for how long (cmux-tui `cli/lifecycle.rs`). A failure is
    /// logged and left to the new daemon's start.
    private func premigrateRegistry(logger: Logger) async {
        do {
            let result = try await ProcessRunner.run(
                executable: configuration.binary,
                arguments: ["--session", configuration.session, "--json", "server", "premigrate-registry"],
                // Only a backstop past the command's own bound.
                environment: await ensureEnvironment(), timeout: .seconds(900), clock: clock)
            logger.info("registry premigrate exit \(result.status): \(String(decoding: result.stdout, as: UTF8.self), privacy: .public)")
        } catch {
            logger.error("registry premigrate failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// The running owner lacks `capability`, which the bundled build serves (an older build, or a
    /// dev daemon whose build is unknown, so `handOffIfStale` kept it): hand it off to the bundled
    /// build the same way, once per daemon. Terminals keep running and the next `ensure` starts
    /// the bundled build with this launcher's arguments. False for an external binary (it would
    /// start as itself again) and when the daemon refused. True while that daemon is still
    /// exiting for this handoff (a page retry during the exit), so the caller keeps waiting.
    public func handOffForCapability(_ capability: String, identity: DaemonIdentity,
                                     using connection: DaemonConnection) async -> Bool {
        guard configuration.binaryIsBundled, !identity.supports(capability) else { return false }
        if handoff.exiting == identity.pid { return true }
        // Once per launcher: the bundled build serves the capability, so a second owner without it
        // is not ours to restart again (no loop).
        guard handoff.begin(bundled: "capability:\(capability)", pid: identity.pid) else { return false }
        return await requestHandoff(identity: identity, using: connection)
    }

    /// The private Chief owner has the current build settings and verifies this app.
    package func confirmChiefOwner(_ identity: DaemonIdentity) {
        handoff.confirmChief(identity)
    }

    /// The running owner does not verify this app's install key (an older build or `cmux chief`
    /// started it without one): hand it off once until verified, so the next `ensure`
    /// starts it with the key on stdin. Only a launcher that holds a key (an unsigned build); the
    /// caller decides when a restart is safe. False when the daemon refused.
    public func handOffForInstallKey(identity: DaemonIdentity, using connection: DaemonConnection) async -> Bool {
        guard configuration.installKey != nil,
              handoff.beginChief(.installKey, owner: identity) else { return false }
        return await requestHandoff(identity: identity, using: connection)
    }

    /// The running owner works in another cloud build space than this app's (an older build of
    /// this tag started it without `CMUX_BUILD_SPACE`, so its cloud calls reach nightly's data): hand
    /// it off once until verified, so the next `ensure` starts it with this app's space.
    /// False when the daemon refused.
    public func handOffForBuildSpace(identity: DaemonIdentity, using connection: DaemonConnection) async -> Bool {
        guard handoff.beginChief(.buildSpace, owner: identity) else { return false }
        return await requestHandoff(identity: identity, using: connection)
    }

    /// The person confirmed "Restart cmux-tui" (a server update, plans/cmux-next/server-updates-DESIGN.md):
    /// hand the running daemon off so the next `ensure` starts the bundled build. Terminals keep
    /// running, as in every handoff. Once per daemon process; false for an external binary (it
    /// would start as itself again) and when the daemon refused.
    public func handOffForUpdate(identity: DaemonIdentity, using connection: DaemonConnection) async -> Bool {
        guard configuration.binaryIsBundled,
              handoff.begin(bundled: "update:\(identity.pid)", pid: identity.pid) else { return false }
        return await requestHandoff(identity: identity, using: connection)
    }

    /// The handshake refused the running owner: it speaks another protocol or lacks a capability
    /// this app requires, as an owner an older build started does after an update that changed the
    /// protocol. Hand it off to the bundled build the same way as an owner of another build
    /// (`handOffIfStale`), on the refused connection: `shutdown-daemon` without `end_terminals`
    /// leaves every terminal host alive, the next connect waits for the owner to exit and runs
    /// `server ensure` from the bundled binary, and the new owner adopts the hosts. Only for the
    /// bundled binary (an external one would start as itself again), only an owner of this
    /// launcher's session (never one that serves another build's or home's session), and once per
    /// launcher (the bundled build is compatible, so a second incompatible owner is not ours to
    /// restart again). True while that owner is still exiting for this handoff; false when the
    /// daemon refused, so the refusal shows.
    func handOffIncompatible(identity: DaemonIdentity, on transport: LineTransport) async -> Bool {
        guard configuration.binaryIsBundled, identity.pid > 1, identity.session == configuration.session else { return false }
        if handoff.exiting == identity.pid { return true }
        guard handoff.begin(bundled: "incompatible", pid: identity.pid) else { return false }
        return await shutDown(identity) { try await DaemonConnection.perform($0, on: transport) }
    }

    /// `configuration` with this launcher's incompatible-owner handoff (`handOffIncompatible`), for
    /// the app's own connections to its local daemon.
    public func handingOffIncompatibleOwners(_ configuration: DaemonConnection.Configuration) -> DaemonConnection.Configuration {
        var configuration = configuration
        let launcher = self
        configuration.incompatibleOwner = { identity, transport in
            await launcher.handOffIncompatible(identity: identity, on: transport)
        }
        return configuration
    }

    /// Sent with no request of `connection` in flight; requests made meanwhile go to the next
    /// daemon (`DaemonConnection.quietHandoff`), so a handoff never cuts a Home send.
    private func requestHandoff(identity: DaemonIdentity, using connection: DaemonConnection, reserved: Bool = false) async -> Bool {
        // A premigration can finish after a successor has already subscribed. Check
        // before waiting for quiet and again after the wait, before marking an exit.
        if reserved, await connection.ready?.serves(identity) != true { return false }
        return await connection.quietHandoff { [self] in
            guard await connection.ready?.serves(identity) == true else {
                if !reserved { handoff.cancel(pid: identity.pid) }
                return false
            }
            if reserved { handoff.exit(pid: identity.pid) }
            if configuration.binaryIsBundled, identity.supports(Self.takeOverCapability) { return await takeOver(identity) }
            return await shutDown(identity) { try await connection.request($0) }
        }
    }

    /// The owner capability for a warm takeover (RFD 0082 path 4, `cmux-tui-core` `server/takeover.rs`).
    static let takeOverCapability = "daemon-takeover-v1"

    /// Warm takeover (RFD 0082 path 4): `server ensure --take-over-from PID:GENERATION` starts the
    /// bundled owner beside the running one, which hands it the listening socket and the session, so
    /// the socket never goes away and views resume from their offsets instead of a replay from row 0.
    /// No stop is sent. The old owner exits once it handed over; nothing waits that out, since the
    /// socket already reaches the new owner. False when the takeover failed; the old owner then runs on.
    private func takeOver(_ identity: DaemonIdentity) async -> Bool {
        defer { handoff.cancel(pid: identity.pid) }
        do {
            _ = try await ensure(takingOverFrom: identity)
            return true
        } catch {
            return false
        }
    }

    /// `shutdown-daemon` (no `end_terminals`: the terminals live on) for `identity` through `send`.
    /// A refusal or a failed request ends the handoff (`DaemonHandoffState.cancel`).
    private func shutDown(_ identity: DaemonIdentity,
                          send: (ShutdownDaemonRequest) async throws -> ShutdownDaemonRequest.Response) async -> Bool {
        do {
            let reply = try await send(ShutdownDaemonRequest(pid: identity.pid, generation: identity.generation))
            guard reply.accepted != false else {
                handoff.cancel(pid: identity.pid)
                return false
            }
        } catch {
            handoff.cancel(pid: identity.pid)
            return false
        }
        return true
    }
}
