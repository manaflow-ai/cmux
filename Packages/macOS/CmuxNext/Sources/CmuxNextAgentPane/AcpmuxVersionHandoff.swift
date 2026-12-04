import Darwin
import Foundation
import CmuxNextWakeups
import os
import CmuxNextCompat
import Security

/// After an update: hand a running acpmux daemon of another build off to the
/// bundled build (plans/cmux-next/durable-sessions.md section 3), and one whose
/// executable was replaced with the app's bundle whatever its build
/// (``replaced(pid:)``), also mid-turn, with no wait for idle. A daemon that runs
/// its agents under agent hosts (`_acpmux/status` `agentHosts`) detaches them on
/// SIGTERM and the new daemon adopts them. One without agent hosts (a build from
/// before them, or `ACPMUX_AGENT_HOSTS=0`) ends its agents, but keeps its chats on
/// disk (`store.mode` `local`): the new daemon reads them back and each agent
/// resumes its chat on its next prompt, a turn running then is cut. Only a daemon
/// that keeps neither (a memory store without agent hosts) keeps running until it
/// exits on its own: its chats would be lost (``keepsItsChats(agentHosts:chatsOnDisk:)``).
///
/// A daemon from an older macOS login session is handed off the same way (``LoginSessions``): a
/// WindowServer crash or a log out ends the login, the app quits, and the daemon keeps running in
/// the ended session, where its agents cannot read the login keychain or the user's preferences.
nonisolated enum AcpmuxVersionHandoff {
    enum Decision: Equatable, Sendable {
        case keep(String)
        case restart
    }

    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "agent-pane.acpmux")
    /// The handoffs this app process already made, by socket and bundled build: never twice on
    /// one socket. One key per socket, not per build: two homes (the app's and a Chief home's own
    /// acpmux) can each run a daemon from one replaced bundle, and with a key per build alone the
    /// first handoff barred the second, whose chats stayed refused until a relaunch (cosmic-gray,
    /// 2026-10-25).
    private static let handedOff = Mutex<Set<String>>([])

    /// `acpmux 0.1.0 (<build>)` -> `<build>`.
    static func build(fromVersion version: String) -> String? {
        guard let open = version.firstIndex(of: "("), let close = version.lastIndex(of: ")"), open < close else {
            return nil
        }
        let build = version[version.index(after: open)..<close].trimmingCharacters(in: .whitespaces)
        return build.isEmpty ? nil : build
    }

    /// Whether a daemon keeps its chats across a restart: its agents under agent hosts, or its
    /// chats on disk to resume from. False only for a memory store without agent hosts.
    static func keepsItsChats(agentHosts: Bool, chatsOnDisk: Bool) -> Bool {
        agentHosts || chatsOnDisk
    }

    static func decide(_ running: String?, _ bundled: String?, _ agentHosts: Bool, chatsOnDisk: Bool,
                       replaced: Bool = false) -> Decision {
        let keeps = keepsItsChats(agentHosts: agentHosts, chatsOnDisk: chatsOnDisk)
        if replaced { return keeps ? .restart : .keep("its chats would be lost: a memory store without agent hosts") }
        guard let running else { return .keep("running build unknown") }
        guard let bundled else { return .keep("bundled build unknown") }
        if running == bundled { return .keep("same build") }
        guard keeps else { return .keep("its chats would be lost: a memory store without agent hosts") }
        return .restart
    }

    /// Whether the daemon's agent launch policy (`_acpmux/status` `agentLaunch`) is not the one this
    /// app would start it with (`environment`, its daemon environment). The daemon reads the
    /// policy from the environment it started with, and it outlives the app: a GUI test run of a
    /// tag starts it with `ACPMUX_AGENT_LAUNCH=deny`, and every later launch of that tag reused it,
    /// so each new chat said "agent launch is disabled in this build session" (cmuxterm-hq#5545).
    /// The other way round, a test app reusing a person's daemon would start real agents. A daemon
    /// that does not report its policy is taken as it is.
    static func launchPolicyDiffers(daemon: String?, environment: [String: String]) -> Bool {
        guard let daemon else { return false }
        return (daemon.lowercased() == "deny") != AcpmuxEnvironment.agentLaunchDisabled(environment)
    }

    /// Whether a lookup that may start daemons stops the one `status` describes: another build or a
    /// replaced bundle (``decide(_:_:_:chatsOnDisk:replaced:)``), or, when its chats survive the
    /// restart, another agent launch policy (``launchPolicyDiffers(daemon:environment:)``) or an
    /// older login session (``LoginSessions/outlived(pid:)``).
    static func restarts(_ status: AcpmuxStatus, bundled: String?, replaced: Bool, policyDiffers: Bool,
                         outlivedLogin: Bool = false) -> Bool {
        if decide(status.build, bundled, status.agentHosts, chatsOnDisk: status.chatsOnDisk, replaced: replaced) == .restart {
            return true
        }
        return (policyDiffers || outlivedLogin) && keepsItsChats(agentHosts: status.agentHosts, chatsOnDisk: status.chatsOnDisk)
    }

    /// The macOS login session of this app and of a daemon, by audit session id. The daemon a launch
    /// starts inherits the app's session; one that runs in another session outlived the login it
    /// started in (2026-12-03: WindowServer crashed at 15:15, the person logged in again, and the
    /// NIGHTLY daemon from 12:44 ran on in session 100024 while the new login was 103876; every
    /// Claude chat then failed "Not logged in" and Codex "Failed to synchronize managed
    /// preferences", while the same `claude` in a terminal was signed in). That daemon still reports
    /// `loginSession` true: its ended session keeps its graphic access bit.
    struct LoginSessions: Sendable {
        /// This app's audit session id, nil when this app is not in a login with graphic access (a
        /// test runner or a launch from ssh): such an app never hands a daemon off for its session.
        var app: @Sendable () -> UInt32?
        /// The audit session id of process `pid`, nil when it cannot be read.
        var process: @Sendable (Int32) -> UInt32?

        static let live = LoginSessions(app: LoginSessions.appSession, process: LoginSessions.processSession(pid:))

        /// Whether daemon `pid` runs in another login session than this app: both read, and not equal.
        func outlived(pid: Int32) -> Bool {
            guard let app = app(), let daemon = process(pid) else { return false }
            return app != daemon
        }

        /// `SessionGetInfo` for this process: its session id when the session has graphic access.
        @Sendable static func appSession() -> UInt32? {
            var id = SecuritySessionId()
            var attributes = SessionAttributeBits()
            // `callerSecuritySession` is `(SecuritySessionId)-1`, a macro Swift does not import.
            guard SessionGetInfo(SecuritySessionId.max, &id, &attributes) == errSecSuccess,
                  attributes.contains(.sessionHasGraphicAccess) else { return nil }
            return id
        }

        /// The audit session id in process `pid`'s audit token (`val.6`, `audit_token_to_asid`).
        @Sendable static func processSession(pid: Int32) -> UInt32? {
            AcpmuxDaemonStop.auditToken(pid: pid).map { $0.val.6 }
        }
    }

    /// Whether daemon `pid` runs an executable whose file is gone: the app's bundle was replaced
    /// in place after the daemon started (update-dev-daily.sh renames the old bundle aside and
    /// deletes it; a reinstall), so it is an earlier install of this app. The server peer check
    /// refuses it whatever its build, since its executable is not the bundled one, and every chat
    /// would say acpmux did not start (cx-ame2k). Another install's daemon (another
    /// copy of the same build, or an older build on `~/.acpmux`) runs a file that still exists.
    static func replaced(pid: Int32) -> Bool {
        guard kill(pid, 0) == 0 else { return false }
        guard let path = executablePath(pid: pid) else { return true }
        return !FileManager.default.fileExists(atPath: path)
    }

    /// The executable path of process `pid` (`proc_pidpath`), nil when unknown.
    static func executablePath(pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    #if DEBUG
    /// DEBUG only: whether `environment` runs the `CMUX_NEXT_ACPMUX_BIN` override and the daemon
    /// at `runningPath` is another binary (the bundled acpmux, or an earlier override). The server
    /// peer check refuses such a daemon whatever its build, so a swap restarts it like a replaced
    /// bundle would; comparing builds alone keeps it when both binaries come from one commit.
    static func swapsOverride(runningPath: String?, override: URL?, executable: URL) -> Bool {
        guard let override, override == executable, let runningPath else { return false }
        return URL(fileURLWithPath: runningPath).resolvingSymlinksInPath().path != executable.resolvingSymlinksInPath().path
    }
    #endif

    /// The bundled acpmux's build (`<executable> --version`).
    static func bundledBuild(_ environment: AcpmuxEnvironment) async -> String? {
        guard let outcome = try? await AsyncProcess().run(ProcessRequest(environment.executable, ["--version"])) else { return nil }
        return build(fromVersion: outcome.text)
    }

    /// Hands the daemon described by `status` off when it runs another build or
    /// a replaced bundle's executable, and keeps its agents across a restart.
    /// Returns true when it stopped that daemon, so the caller starts the
    /// bundled one.
    static func handOffIfStale(_ status: AcpmuxStatus, environment: AcpmuxEnvironment, daemons: AcpmuxLocalDaemons,
                               sessions: LoginSessions = .live) async -> Bool {
        let bundled = await bundledBuild(environment)
        AgentPaneLaunchTimings.shared.mark("acpmux.bundled_build_read")
        let isReplaced = runsReplacedExecutable(status, environment: environment, log: true)
        let policy = launchPolicyDiffers(daemon: status.agentLaunch, environment: environment.childEnvironment)
        let outlived = status.pid.map(sessions.outlived(pid:)) ?? false
        guard restarts(status, bundled: bundled, replaced: isReplaced, policyDiffers: policy, outlivedLogin: outlived),
              let pid = status.pid else {
            return false
        }
        if policy {
            logger.info("acpmux \(pid) runs agent launch \(status.agentLaunch ?? "?", privacy: .public); this app's is \(AcpmuxEnvironment.agentLaunchDisabled(environment.childEnvironment) ? "deny" : "allow", privacy: .public)")
        }
        if outlived {
            logger.info("acpmux \(pid) runs in login session \(sessions.process(pid).map(String.init) ?? "?", privacy: .public); this app's is \(sessions.app().map(String.init) ?? "?", privacy: .public)")
        }
        let key = handOffKey(environment, bundled: bundled, pid: pid)
        // The key is used up and Settings' daemon line marked restarting in one step, so a read
        // that finds the key used finds the mark too (``AcpmuxDaemonSummary/current(_:daemons:)``). The
        // line says restarting until the lookup that starts the bundled one settles
        // (AgentPaneHost.findOrStart), or until this handoff fails.
        let inserted = handedOff.withLock { keys in
            let inserted = keys.insert(key).inserted
            if inserted { daemons.mark(home: environment.home, restarting: true) }
            return inserted
        }
        guard inserted else {
            logger.error("acpmux \(pid) at \(environment.socketPath, privacy: .public) still runs build \(status.build ?? "?", privacy: .public) after this app handed that socket off to \(bundled ?? "?", privacy: .public) once")
            return false
        }
        guard daemons.claimAutomaticStop(home: environment.home, pid: pid, why: "runs build \(status.build ?? "?")") else {
            // Not handed off: the socket's one handoff stays for a lookup once the window has room.
            handedOff.withLock { keys in
                keys.remove(key)
                daemons.mark(home: environment.home, restarting: false)
            }
            return false
        }
        logger.info("acpmux \(pid) runs build \(status.build ?? "?", privacy: .public)\(isReplaced ? " from a replaced bundle" : "", privacy: .public)\(status.agentHosts ? "" : " without agent hosts; its chats resume from disk", privacy: .public); handing off to \(bundled ?? "?", privacy: .public)")
        let trigger = isReplaced ? "replaced executable" : policy ? "agent launch policy differs"
            : outlived ? "older login session" : "another build"
        let reason = "version handoff: \(trigger) (build \(status.build ?? "?") -> \(bundled ?? "?"))"
        // A replaced bundle's daemon swaps to the installed build itself, make-before-break.
        if isReplaced, await swapReplaced(environment, pid: pid, reason: reason) { return true }
        do {
            try await handOffShutdown(environment, pid: pid, reason: reason)
            AgentPaneLaunchTimings.shared.mark("acpmux.handoff_shutdown_sent")
        } catch {
            logger.error("acpmux handoff request failed: \(String(describing: error), privacy: .public); the next lookup tries again")
            // A request that never reached the daemon used nothing up: the socket's one handoff
            // stays for the next lookup. Kept used, it left the replaced daemon running for the
            // whole launch, and every chat's person proof with it ("Unverified sender", 2026-11-10).
            handedOff.withLock { keys in
                keys.remove(key)
                daemons.mark(home: environment.home, restarting: false)
            }
            return false
        }
        // The old daemon holds its lock until it exits; the new one needs it.
        let exited = await AgentPaneProcessExit(pid: pid).event(within: .seconds(15))
        if !exited { daemons.mark(home: environment.home, restarting: false) }
        return exited
    }

    /// How long a replaced daemon's own swap may take: the new build's `--version` (10 s), its
    /// take-over start asking for the home (15 s), and the old daemon's stop (acpmux
    /// `daemon/exe_swap.rs` `READY_WITHIN`, `HANDOVER_WITHIN`).
    static let swapWithin: Duration = .seconds(45)

    /// For daemon `pid`, whose executable an update replaced: asks it to swap to the installed
    /// build itself (``AcpmuxStatusClient/swapOrStop(socketPath:home:reason:deadline:)``) instead of
    /// stopping it. The app cannot check that daemon, so cannot hand it this launch's person key;
    /// its stop left every chat with no daemon until the app's next one started (Leo's NIGHTLY,
    /// 2026-11-22 23:44Z, 4.6 s), and a new build that does not run then had none at all. The old
    /// daemon serves until the new one takes the home. True once `pid` exited (the installed build
    /// serves the home, or starts to); false when the ask did not reach it or its swap did not end
    /// within ``swapWithin``: the caller stops it as before.
    static func swapReplaced(_ environment: AcpmuxEnvironment, pid: Int32, reason: String) async -> Bool {
        let swapping: Bool
        do {
            swapping = try await AcpmuxStatusClient.swapOrStop(socketPath: environment.socketPath, home: environment.home,
                                                               reason: reason, deadline: AcpmuxEnvironment.answerDeadline)
        } catch {
            logger.error("acpmux \(pid) swap request failed: \(String(describing: error), privacy: .public); stopping it instead")
            return false
        }
        // A daemon from before `swapIfReplaced` took the ask as a stop: wait for it as for one.
        let within: Duration = swapping ? swapWithin : .seconds(15)
        if await AgentPaneProcessExit(pid: pid).event(within: within) {
            logger.info("acpmux \(pid) runs a replaced bundle; \(swapping ? "it swapped to the installed build" : "it stopped", privacy: .public)")
            return true
        }
        logger.error("acpmux \(pid) runs a replaced bundle and did not \(swapping ? "swap" : "stop", privacy: .public) within \(String(describing: within), privacy: .public); stopping it")
        return false
    }

    /// Stops `environment`'s daemon `pid` for a handoff: `_acpmux/shutdown` (agents kept), and when
    /// that ask misses its `deadline` (a busy daemon's request path waits behind a slow chat), SIGTERM,
    /// which acpmux takes as the same restart handoff (``AcpmuxDaemonStop/finishHandOff(_:pid:)``).
    /// Without it the old build's daemon ran on until it answered (over a minute at Leo's 08:05Z
    /// restart) while the new app waited for it. Throws the ask's failure when nothing was sent.
    /// `reason` is logged by the daemon with its stop (every stop names why).
    @concurrent static func handOffShutdown(
        _ environment: AcpmuxEnvironment, pid: Int32, reason: String, deadline: Duration = .seconds(2),
        shutdown: @Sendable (AcpmuxEnvironment, String, Duration) async throws -> Void = AcpmuxVersionHandoff.askShutdown,
        finish: @Sendable (AcpmuxEnvironment, Int32) async -> Bool = AcpmuxVersionHandoff.finishBySignal
    ) async throws {
        do {
            try await shutdown(environment, reason, deadline)
        } catch let missed as AgentPaneDeadlineExceeded {
            guard await finish(environment, pid) else { throw missed }
            logger.notice("acpmux \(pid): \(missed.description, privacy: .public); stopped by SIGTERM instead")
        }
    }

    // Named functions, not async closure literals, as default arguments (crash ratchet, cx-bsue).
    /// `_acpmux/shutdown` to `environment`'s daemon within `deadline` (``handOffShutdown``'s ask).
    @Sendable static func askShutdown(_ environment: AcpmuxEnvironment, reason: String, deadline: Duration) async throws {
        try await AcpmuxStatusClient.shutdown(socketPath: environment.socketPath, home: environment.home, reason: reason,
                                              deadline: deadline)
    }

    /// SIGTERM to `environment`'s daemon `pid` (``handOffShutdown``'s fallback).
    @Sendable static func finishBySignal(_ environment: AcpmuxEnvironment, pid: Int32) async -> Bool {
        await AcpmuxDaemonStop().finishHandOff(environment, pid: pid)
    }

    /// What a lookup would do with the daemon `status` describes (Settings' daemon line,
    /// ``AcpmuxDaemonSummary``): whether it runs a replaced bundle's executable, and whether
    /// ``handOffIfStale(_:environment:daemons:)`` would stop it now. An attached daemon is never
    /// handed off (a lookup never starts or stops one), nor a socket this launch handed off once.
    static func handsOff(_ status: AcpmuxStatus, environment: AcpmuxEnvironment, bundled: String?,
                         sessions: LoginSessions = .live) -> (replaced: Bool, handsOff: Bool) {
        let isReplaced = runsReplacedExecutable(status, environment: environment, log: false)
        let policy = launchPolicyDiffers(daemon: status.agentLaunch, environment: environment.childEnvironment)
        let outlived = status.pid.map(sessions.outlived(pid:)) ?? false
        guard !environment.isAttached,
              restarts(status, bundled: bundled, replaced: isReplaced, policyDiffers: policy, outlivedLogin: outlived),
              let pid = status.pid else { return (isReplaced, false) }
        let key = handOffKey(environment, bundled: bundled, pid: pid)
        return (isReplaced, !handedOff.withLock { $0.contains(key) })
    }

    /// The once-per-socket key of a handoff (``handedOff``), per launch policy too: a handoff to
    /// the bundled build must not use up the one that later takes a daemon a GUI test restarted
    /// with launches off (cmuxterm-hq#5545).
    private static func handOffKey(_ environment: AcpmuxEnvironment, bundled: String?, pid: Int32) -> String {
        let policy = AcpmuxEnvironment.agentLaunchDisabled(environment.childEnvironment) ? "deny" : "allow"
        return "\(environment.socketPath) \(bundled ?? "pid \(pid)") launch=\(policy)"
    }

    /// Whether the daemon `status` describes runs an executable an update replaced, or (DEBUG)
    /// another binary than the `CMUX_NEXT_ACPMUX_BIN` override.
    private static func runsReplacedExecutable(_ status: AcpmuxStatus, environment: AcpmuxEnvironment, log: Bool) -> Bool {
        #if DEBUG
        let swapped = status.pid.map { swapsOverride(runningPath: executablePath(pid: $0),
                                                     override: AcpmuxEnvironment.debugExecutableOverride,
                                                     executable: environment.executable) } ?? false
        if swapped, log, let pid = status.pid {
            logger.info("acpmux \(pid) runs another binary than \(AcpmuxEnvironment.executableOverrideKey, privacy: .public) \(environment.executable.path, privacy: .public)")
        }
        return swapped || (status.pid.map(Self.replaced(pid:)) ?? false)
        #else
        return status.pid.map(Self.replaced(pid:)) ?? false
        #endif
    }
}

/// Waits for a process to exit through the kernel's exit event (no polling).
public nonisolated struct AgentPaneProcessExit: Sendable {
    public let pid: Int32

    public init(pid: Int32) { self.pid = pid }

    private final class Once: Sendable {
        let done = Mutex(false)
        let deadline = Mutex<Task<Void, Never>?>(nil)
        func first() -> Bool {
            done.withLock { flag in
                defer { flag = true }
                return !flag
            }
        }
    }

    /// True at the exit; false when `timeout` passes first. A nil `timeout` waits for the exit only.
    /// `armed` runs once the exit watch is resumed and before the check for an exit that came
    /// first, so a signal sent there cannot end the process unseen. The watch's registration with
    /// the kernel may still be in flight then: a caller that must signal only the process it
    /// found registers its own kernel exit watch (kqueue `EVFILT_PROC`) before it checks that process.
    /// It returns the answer when there is nothing to wait for (nil: wait).
    public func event(within timeout: Duration?, armed: () -> Bool? = { nil }) async -> Bool {
        let pid = self.pid
        return await withCheckedContinuation { continuation in
            let once = Once()
            let queue = DispatchQueue(label: "cmux.next.agent-pane.acpmux-exit.\(pid)")
            nonisolated(unsafe) let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
            let finish: @Sendable (Bool) -> Void = { exited in
                guard once.first() else { return }
                source.cancel()
                once.deadline.withLock { $0?.cancel() }
                continuation.resume(returning: exited)
            }
            if let timeout {
                // task-owner: the bounded deadline of this one wait; cancelled when the exit arrives
                let timer = Task {
                    // wakeup-allow: one bounded deadline per handoff (rare); cancelled at the exit event
                    try? await Task.sleep(for: timeout)
                    if !Task.isCancelled { finish(false) }
                }
                once.deadline.withLock { $0 = timer }
            }
            source.setEventHandler { finish(true) }
            source.resume()
            if let answer = armed() {
                finish(answer)
                return
            }
            if kill(pid, 0) != 0 && errno == ESRCH { finish(true) }
        }
    }
}

extension AcpmuxEnvironment {
    /// Before an update's quit: the relaunched app is expected, so the daemon serves on through
    /// the gap instead of stopping 2 s after this app is gone, and follows the new app once it
    /// connects (acpmux `daemon/owner_relaunch.rs`: `owner-relaunch.json` in the acpmux home, as
    /// `acpmux daemon expect-relaunch` writes it). Without it every update stopped the daemon.
    /// Atomic; a failure only logs: the daemon then stops as on a quit and the app starts it again. The encode and
    /// the write run off the main actor; the quit awaits them, so the marker is on disk before the app goes.
    @concurrent nonisolated public func expectRelaunch(within seconds: Int = 60, reason: String = "an app update") async {
        let untilMs = Int((Date().timeIntervalSince1970 + Double(min(max(seconds, 1), 300))) * 1000)
        let body: [String: Any] = ["untilMs": untilMs, "reason": reason, "pid": Int(getpid())]
        let url = home.appendingPathComponent("owner-relaunch.json", isDirectory: false)
        do {
            let data = try JSONSerialization.data(withJSONObject: body)
            try data.blockingWrite(to: url, options: .atomic)
        } catch {
            Logger(subsystem: "com.cmuxterm.app.next", category: "agent-pane.acpmux")
                .error("relaunch marker not written: \(String(describing: error), privacy: .public)")
        }
    }
}
