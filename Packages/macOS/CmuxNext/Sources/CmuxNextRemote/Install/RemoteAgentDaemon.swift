public import CmuxNextCloud
import CmuxNextCompat
public import Foundation
import os

/// What `cmux-tui acp --json daemon status` says about a machine's agent daemon (acpmux), read
/// over ssh. The app's keyed restart, its handoff after an install and its update check read it
/// (cx-oa6ah, cx-brq9m, cx-3r9mt). An unreadable status is nil: every caller then leaves the
/// daemon as it is (fail closed).
public struct RemoteAgentDaemonStatus: Sendable, Equatable {
    public let running: Bool
    public let ready: Bool
    public let agentHosts: Bool
    public let liveAgents: Int?
    public let remoteSessions: Int?
    public let personKey: Bool
    public let personInstance: String?

    public init?(json: String) {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] else { return nil }
        running = object["running"] as? Bool != false
        ready = object["ready"] as? Bool == true
        agentHosts = object["agentHosts"] as? Bool == true
        liveAgents = object["liveAgents"] as? Int
        remoteSessions = object["remoteSessions"] as? Int
        personKey = object["personKey"] as? Bool == true
        personInstance = object["personInstance"] as? String
    }

    /// The status of a Cloud machine's daemon, through the authenticated Cloud machine route (`api`'s exec), for older
    /// cmux-tui builds that do not serve `agent-session-start-keyed-reason-v1`. Nil when it could not be read.
    public static func read(cloudMachine machine: String, api: CloudDaemon) async -> RemoteAgentDaemonStatus? {
        guard let result = try? await api.exec(machine, command: cloudStatusCommand, timeoutMs: 10_000), result.exitCode == 0 else { return nil }
        return RemoteAgentDaemonStatus(json: result.stdout)
    }

    /// The machine's exec script of ``read(cloudMachine:api:)``: the status as `cmux-tui` prints it; exit 82 with no cmux-tui.
    /// A provider's exec may run with no login profile (HOME unset, or the provider's own `/root`), so HOME is the exec
    /// user's home from the passwd database, else the image's work user's: the daemon's socket is under it. Read from
    /// `$HOME`, the status was unreadable on every Cloud start, and the keyed restart never ran beside the login.
    public static let cloudStatusCommand = [
        "set -eu",
        #"h=$(getent passwd "$(id -un)" 2>/dev/null | cut -d: -f6 || true)"#,
        #"[ -z "$h" ] || HOME=$h"#,
        #"export HOME="${HOME:-/home/cmux}""#,
        #"b="$HOME/.cmux/bin/cmux-tui""#,
        #"[ -x "$b" ] || exit 82"#,
        #""$b" acp --json daemon status </dev/null"#,
    ].joined(separator: "; ")

    /// Whether an answer to `acp daemon status` comes from a cmux-tui with no `acp` command: it is
    /// older than the agent daemon and cannot run one, which is a readable answer.
    static func predatesAgentDaemon(_ answer: String) -> Bool {
        answer.contains("unknown resource scope") && answer.contains("acp")
    }

    /// ``mayUpdateAutomatically(ownInstance:)`` for the machine's daemon; an unreadable status is false.
    public static func mayUpdateAutomatically(_ host: SSHHost, ownInstance: String?, environment: [String: String]) async -> Bool {
        guard let result = await run(host, environment: environment) else { return false }
        if result.status != 0 { return predatesAgentDaemon(result.stdout + result.stderr) }
        return RemoteAgentDaemonStatus(json: result.stdout)?.mayUpdateAutomatically(ownInstance: ownInstance) == true
    }

    private static func run(_ host: SSHHost, environment: [String: String]) async -> SSHProcessResult? {
        try? await SSHProcessRunner.run(
            SSHCommandLine().command(host, "\(host.remoteBinary) acp --json daemon status </dev/null"),
            environment: environment, deadline: .seconds(10), label: "acpmux status \(host.destination)")
    }

    public static func read(_ host: SSHHost, environment: [String: String]) async -> RemoteAgentDaemonStatus? {
        guard let status = await run(host, environment: environment), status.status == 0 else { return nil }
        return RemoteAgentDaemonStatus(json: status.stdout)
    }

    /// The fallback rule for a cmux-tui without `agent-session-start-keyed-reason-v1` (the rule
    /// lives in cmux-tui's `keyed_restart_reason`): nothing to lose in a keyed restart.
    public var idleForKeyedRestart: Bool {
        !running || (ready && agentHosts && liveAgents == 0 && remoteSessions == 0)
    }

    /// The POSIX script (for `SSHCommandLine.script`) that stops the machine's agent daemon for a handoff, as an update restart
    /// (`--restart`): hosted agents keep running for the new run, and a chat waiting on a provider
    /// retry resumes there (a plain shutdown records `auto_resume_stopped`). An older CLI that does
    /// not know `--restart` gets `--keep-agents` alone, the way acpmux's own host update falls back
    /// (`SHUTDOWN_KEEPING_AGENTS` in acpmux `cli/hosts.rs`); any other failure is not retried.
    public static func shutdownKeepingAgents(binary: String) -> String {
        "out=$(\(binary) acp daemon shutdown --keep-agents --restart </dev/null 2>&1) || case \"$out\" in "
            + "*\"unexpected argument '--restart'\"*) \(binary) acp daemon shutdown --keep-agents </dev/null ;; esac"
    }

    /// cx-brq9m: why the handoff after an install leaves this daemon as it is; nil when the keyed
    /// restart may hand it over to the new binary (it keeps agent hosts: every hosted agent is
    /// adopted). A session proxied from a peer acpmux would end with this run, so it stays.
    public var handoffBlocker: String? {
        if !agentHosts { return "no agent hosts" }
        if remoteSessions != 0 { return "peer sessions" }
        return nil
    }

    /// cx-3r9mt: whether an automatic update may run: none runs, or it holds no other client's
    /// person key (none, or `ownInstance`). Live agents and peer sessions do not hold it back (Leo,
    /// 2026-10-21: the daemon update never waits for idle): the install hands terminals to the new
    /// daemon, and the agent daemon's handoff after it (``handoffBlocker``) adopts every hosted agent
    /// and leaves a run with peer sessions as it is. A busy machine that waited for idle kept an
    /// older cmux-tui, and its fixes, until someone clicked Update. (Move to the remote cmux-tui
    /// with the other agent-daemon checks, cx-3r9mt move-to-Rust item.)
    public func mayUpdateAutomatically(ownInstance: String?) -> Bool {
        guard running else { return true }
        return !(personKey && personInstance != ownInstance)
    }
}

/// A daemon run's reply to `_acpmux/person_holds` (cx-0q7o): the answer only a run that holds the
/// app's person key can give for the nonce.
public struct RemotePersonHoldsReply: Sendable {
    public let proof: String?
    public let instance: String?
}

/// What the app does about a machine's own cmux-tui by itself.
public enum RemoteAutomaticUpdate: Hashable, Sendable {
    /// Not older than the app's.
    case none
    /// The machine did not say which build it runs.
    case unreadable
    /// Older, and left to the person (Update available): another client holds its agent daemon's key.
    case offer
    /// Older and free to update; its `build_identity` (empty when it names none).
    case install(String)
}

extension SSHHost {
    /// The automatic update this machine may get now: ``updateCheck(binary:environment:)``, then
    /// ``RemoteAgentDaemonStatus/mayUpdateAutomatically(_:ownInstance:environment:)``.
    public func automaticUpdate(binary: URL, ownInstance: String?, environment: [String: String]) async -> RemoteAutomaticUpdate {
        guard let (probe, answer) = await updateCheck(binary: binary, environment: environment) else { return .unreadable }
        guard answer.need == "older" else { return .none }
        guard await RemoteAgentDaemonStatus.mayUpdateAutomatically(self, ownInstance: ownInstance, environment: environment) else { return .offer }
        return .install(probe.buildIdentity ?? "")
    }

    /// Stops the machine's agent daemon for a handoff and starts it with the key `writeKey` writes to the
    /// start command's stdin (never argv, env, a file or a log). `instance`: the run that took it, else nil
    /// and the start's last error line.
    public func restartAgentDaemonKeyed(environment: [String: String],
                                        writeKey: @escaping @Sendable (Int32) -> Void) async throws -> (instance: String?, error: String?) {
        let commandLine = SSHCommandLine()
        _ = try await SSHProcessRunner.run(commandLine.script(self), input: .data(Data(RemoteAgentDaemonStatus.shutdownKeepingAgents(binary: remoteBinary).utf8)),
                                           environment: environment, deadline: .seconds(60), label: "acpmux shutdown \(destination)")
        let started = try await SSHProcessRunner.run(
            commandLine.command(self, "\(remoteBinary) acp --json daemon start --person-key-fd 0"),
            input: .writer(writeKey), environment: environment, deadline: .seconds(60), label: "acpmux keyed start \(destination)")
        let status = (try? JSONSerialization.jsonObject(with: Data(started.stdout.utf8))) as? [String: Any]
        guard started.status == 0, status?["personKey"] as? Bool == true else { return (nil, started.lastStderrLine) }
        return (status?["personInstance"] as? String, started.lastStderrLine)
    }

    /// `_acpmux/person_holds` for `nonce` over the machine's `cmux-tui acp stdio`; a nil reply when
    /// the ssh call gave none (a dropped call: cx-hd3rw asks again), with the call's last error line.
    public func personHolds(nonce: String, environment: [String: String]) async -> (reply: RemotePersonHoldsReply?, error: String) {
        let frames = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1}}"# + "\n"
            + #"{"jsonrpc":"2.0","id":2,"method":"_acpmux/person_holds","params":{"nonce":""# + nonce + #""}}"# + "\n"
        let held = try? await SSHProcessRunner.run(SSHCommandLine().command(self, "\(remoteBinary) acp stdio"),
                                                   input: .data(Data(frames.utf8)), environment: environment,
                                                   deadline: .seconds(30), label: "acpmux person_holds \(destination)")
        let answer = held?.stdout.split(separator: "\n").lazy
            .compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
            .first { ($0["id"] as? Int) == 2 }
        let error = held.map { $0.stderr.split(separator: "\n").last.map(String.init) ?? "" } ?? "ssh failed"
        guard let answer else { return (nil, error) }
        let result = answer["result"] as? [String: Any]
        return (RemotePersonHoldsReply(proof: result?["proof"] as? String, instance: result?["instance"] as? String), error)
    }

    /// cx-3r9mt: the connect-time update check. The machine's build facts (`remote-probe --json
    /// --build-facts`; an older cmux-tui ignores the flag and answers its plain probe, which the
    /// rule counts as older) go to the app's bundled `cmux-tui remote update-need`.
    public func updateCheck(binary: URL, environment: [String: String]) async -> (probe: RemoteProbe, need: RemoteUpdateNeed)? {
        await updateCheck(remoteBinary: remoteBinary, binary: binary, environment: environment)
    }

    /// ``updateCheck(binary:environment:)`` for another cmux-tui on the machine (the person's own
    /// `SSHHost.staticInstallBinary`). A file that is not cmux-tui (classic cmux's relay CLI at the
    /// same path) gives nil: it is never touched.
    public func updateCheck(remoteBinary: String, binary: URL, environment: [String: String]) async -> (probe: RemoteProbe, need: RemoteUpdateNeed)? {
        guard let facts = try? await SSHProcessRunner.run(
            SSHCommandLine().command(self, "\(remoteBinary) remote-probe --json --build-facts </dev/null"),
            environment: environment, deadline: .seconds(20), label: "remote-probe \(destination)"),
            facts.status == 0,
            let line = facts.stdout.split(separator: "\n").last(where: { $0.hasPrefix("{") }),
            let probe = try? RemoteProbe.decode(String(line)), probe.app == "cmux-tui",
            let need = await probe.updateNeed(asking: binary) else { return nil }
        return (probe, need)
    }
}

/// One keyed-restart preparation per machine at a time (two tabs starting at once share it), and
/// (`keepBusy`, the app's own status check) a busy answer kept for a minute so a busy machine
/// costs one status call per minute. The daemon's answer comes with each start, so it keeps none.
public actor RemoteApprovalPreparations {
    public static let shared = RemoteApprovalPreparations()
    private var running: [String: Task<Bool, Never>] = [:]
    /// How long a Cloud start waits on approvals preparation it does not own (another's in-flight key, a status read): past
    /// it the chat starts unkeyed (its Allow shows the restart notice). A prod start took 37 s with 13 s here and a 15 s keyed
    /// retry in the start step; Leo's budget is <30 s from start to response.
    public static let startWait: Duration = .seconds(5)
    private var busyUntil: [String: ContinuousClock.Instant] = [:]
    /// Machines whose preparation is in its keyed restart (a start that joins it waits it out), and machines a start gave up
    /// waiting on (their preparation restarts nothing after that: the start's chat may be on the daemon by then).
    private var restarting: Set<String> = [], gaveUp: Set<String> = []

    /// Called by a preparation right before its keyed restart: false when a start gave up on it (no restart then), else the
    /// restart is marked begun.
    func mayRestart(_ machine: String) -> Bool {
        guard !gaveUp.contains(machine) else { return false }
        restarting.insert(machine)
        return true
    }

    /// `joinBudget` (a Cloud start): a caller that finds another's preparation running waits at most that long for it, then
    /// answers false (its chat starts unkeyed); the preparation itself keeps running for its owner.
    public func run(machine: String, keepBusy: Bool, joinBudget: Duration? = nil, _ work: @escaping @Sendable () async -> Bool) async -> Bool {
        if keepBusy, let until = busyUntil[machine], ContinuousClock.now < until { return false }
        if let task = running[machine] {
            guard let joinBudget else { return await task.value }
            if let answer = await Self.value(of: task, within: joinBudget) { return answer }
            // Its restart already began: the daemon is going down under it, so a chat started now would die with it. Wait it out.
            if restarting.contains(machine), running[machine] == task { return await task.value }
            // Not restarting yet: it never will (`mayRestart`), so this chat starts on the daemon as it is.
            if running[machine] == task { gaveUp.insert(machine) }
            return false
        }
        // task-owner: the machine's one preparation; every caller awaits it
        gaveUp.remove(machine)
        let task = Task { await work() }
        running[machine] = task
        let bound = await task.value
        running[machine] = nil
        restarting.remove(machine)
        gaveUp.remove(machine)
        if keepBusy || bound { busyUntil[machine] = bound ? nil : ContinuousClock.now.advanced(by: .seconds(60)) }
        return bound
    }

    /// A new chat's keyed restart. `daemonSaidSafe` (the daemon answered that it may restart): at once. Else (an older
    /// daemon, or a start turning approvals on ahead of its chat): done when a run already holds the key (`held`), and
    /// only an `idle` daemon restarts, a busy answer kept for a minute. False: the chat starts unkeyed, and its Allow shows
    /// the normal restart notice.
    ///
    /// `enroll` (cmux#73990), when given, goes first: the running daemon takes the key and nothing restarts, so it needs
    /// no status read and no idle daemon. True or false is the answer; nil (the machine takes the key only by a restart)
    /// goes on as above. `enrollOnly`: nil is false, and nothing is kept busy (a start keying beside its connect, which
    /// tries again after it).
    public func prepare(machine: String, daemonSaidSafe: Bool, held: Bool, joinBudget: Duration? = nil, enroll: (@Sendable () async -> Bool?)? = nil,
                        enrollOnly: Bool = false, idle: @escaping @Sendable () async -> Bool, restart: @escaping @Sendable () async -> Bool) async -> Bool {
        let keyed = Self.timed("approvals.key") { [self] in guard await mayRestart(machine) else { return false }; return await restart() }
        let idleNow = Self.timed("approvals.status", idle)
        let classic: @Sendable () async -> Bool
        if daemonSaidSafe { classic = keyed } else { classic = { @Sendable in guard await idleNow() else { return false }; return await keyed() } }
        if !daemonSaidSafe, held { return true }
        guard let enroll else {
            if enrollOnly { return false }
            return await run(machine: machine, keepBusy: !daemonSaidSafe, joinBudget: joinBudget, classic)
        }
        let enrolled = Self.timed("approvals.key", enroll)
        return await run(machine: machine, keepBusy: !daemonSaidSafe && !enrollOnly, joinBudget: joinBudget) {
            if let answer = await enrolled() { return answer }
            if enrollOnly { return false }
            return await classic()
        }
    }

    /// `task`'s value, or nil when it has not finished within `budget` (the task is left running).
    public static func value<T: Sendable>(of task: Task<T, Never>, within budget: Duration) async -> T? {
        let wait = RemoteApprovalBudgetWait<T>()
        Task { wait.finish(await task.value) } // task-owner: hands the shared task's end to this one waiter; ends with `task`
        let timer = Task {
            // wakeup-allow: one-shot budget, cancelled once the wait ends; concurrency-allow: never on the main thread
            do { try await Task.sleep(for: budget) } catch { return }
            wait.finish(nil)
        }
        let value = await withCheckedContinuation { wait.store($0) }
        timer.cancel()
        return value
    }

    /// `work`'s answer, or nil when it gave none within `budget` (a read that is cancelled then: it changes nothing).
    public static func bounded<T: Sendable>(_ budget: Duration, _ work: @escaping @Sendable () async -> T?) async -> T? {
        await value(of: Task { await work() }, within: budget) ?? nil
    }

    /// `work`, marked as its own step `name` (its span from its own start) of the Cloud start whose
    /// ``CloudStartStepRecord`` is current in the task that runs it (`cloud start-session`'s `stages_detail_ms`):
    /// the preparation runs beside the start's other steps, so its parts are timed on a clock of their own.
    /// Outside a recorded start (a pane's Allow) it marks and logs nothing.
    static func timed<T: Sendable>(_ name: String, _ work: @escaping @Sendable () async -> T) -> @Sendable () async -> T {
        work
    }

    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "app.cloud")

    /// Runs `body` while `prep` (a start's keyed-restart prep) runs beside it. The prep belongs to the caller: it is awaited
    /// before this returns, and cancelled first on an error exit, so no restart outlives the start that asked (#39069's review).
    @MainActor public static func owned<T>(_ prep: @escaping @MainActor @Sendable () async -> Bool, _ body: @MainActor () async throws -> T) async throws -> T {
        let task = Task { await prep() } // task-owner: awaited on every exit below
        do {
            let value = try await body()
            _ = await task.value
            return value
        } catch {
            task.cancel()
            _ = await task.value
            throw error
        }
    }

    /// A start's preparation, owned as ``owned(_:_:)``, read once: with `early`, `prepare(true)` runs beside `connect`
    /// (which, when it throws, cancels and awaits it first) and its answer stands, a busy one too (each status read is a
    /// provider exec of 1 to 3 s; reading it again after the connect held the start on a second one); without, `prepare(false)`
    /// runs beside `body`. `again` (cmux#73990: an early enroll on a machine not linked yet, which may not answer before
    /// its daemon is up): a false early answer is followed by `prepare(false)` beside `body`.
    @MainActor public static func owned<T>(early: Bool, again: Bool = false, connect: @MainActor () async throws -> Void,
                                           prepare: @escaping @MainActor @Sendable (_ early: Bool) async -> Bool, _ body: @MainActor () async throws -> T) async throws -> T {
        let ahead: Task<Bool, Never>? = early ? Task { await prepare(true) } : nil // task-owner: awaited (or cancelled, then awaited) on every exit
        do { try await connect() } catch { ahead?.cancel(); _ = await ahead?.value; throw error }
        return try await owned({
            guard let ahead else { return await prepare(false) }
            let answer = await withTaskCancellationHandler(operation: { await ahead.value }, onCancel: { ahead.cancel() })
            guard !answer, again, !Task.isCancelled else { return answer }
            return await prepare(false)
        }, body)
    }
}

/// `machine|bundled commit` pairs whose automatic update ran in this app run (cx-3r9mt): done for
/// good after a success, a skip or an offer, else not tried again before `retry(_:after:)` (a
/// build not published yet, a busy machine), so a failure is not retried on every reconnect.
public struct RemoteAutoUpdateLedger: Sendable {
    private var entries: [String: ContinuousClock.Instant?] = [:]
    public init() {}
    public func mayTry(_ key: String, now: ContinuousClock.Instant = .now) -> Bool {
        guard let entry = entries[key] else { return true }
        guard let retry = entry else { return false }
        return now >= retry
    }
    public mutating func done(_ key: String) { entries[key] = .some(nil) }
    public mutating func retry(_ key: String, after delay: Duration) { entries[key] = .some(ContinuousClock.now.advanced(by: delay)) }
}

/// One caller's budgeted wait on a task others share (``RemoteApprovalPreparations/value(of:within:)``): the first end
/// (the task's value, or nil when the budget ran out) counts; the task itself goes on.
nonisolated final class RemoteApprovalBudgetWait<Value: Sendable>: Sendable {
    private enum State {
        case idle
        case waiting(CheckedContinuation<Value?, Never>)
        case ended(Value?)
    }

    private let state = Mutex(State.idle)

    /// The continuation of the wait; an end that came first resumes it at once.
    func store(_ continuation: CheckedContinuation<Value?, Never>) {
        let ended: Value?? = state.withLock { state in
            if case .ended(let value) = state { return .some(value) }
            state = .waiting(continuation)
            return .none
        }
        if let ended { continuation.resume(returning: ended) }
    }

    /// Ends the wait with `value`; only the first end counts.
    func finish(_ value: Value?) {
        let waiting: CheckedContinuation<Value?, Never>? = state.withLock { state in
            switch state {
            case .ended: return nil
            case .waiting(let continuation):
                state = .ended(value)
                return continuation
            case .idle:
                state = .ended(value)
                return nil
            }
        }
        waiting?.resume(returning: value)
    }
}
