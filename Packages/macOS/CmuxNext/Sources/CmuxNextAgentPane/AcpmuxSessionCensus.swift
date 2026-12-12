import Foundation

/// The local acpmux daemon's agents, counted from `_acpmux/sessions` for the
/// quit dialog (plans/cmux-next/quit-persistence.md 4.1): how many agents
/// keep running after the app quits and how many are in a turn now. Read
/// once when the dialog opens; never polled.
public nonisolated struct AcpmuxSessionCensus: Sendable, Equatable {
    /// Sessions with a running agent process (`ready`, `running`, `waiting`).
    public var live: Int
    /// Sessions in a turn (`running`, or `waiting` for a permission answer).
    public var inTurn: Int
    /// Titles (else names, else ids) of the sessions in a turn, oldest turn first.
    public var inTurnNames: [String]
    /// A Home Chief session is in a turn. Chief sessions are never counted
    /// above (and never ended by a quit).
    public var chiefInTurn: Bool
    /// Sessions whose composer holds unsent text (acpmux's `hasDraft`), the Chief's included: Update
    /// When Idle waits for them.
    public var drafts = 0
    /// Sessions with no turn open whose background work runs (acpmux's `workingBelow`): a background subagent,
    /// a harness background process or a sub-session at work. Update When Idle counts them as working.
    public var workingBelow = 0
    /// The daemon lists `session-idle-facts-v1`, so a summary without `hasDraft` or `workingBelow` means
    /// false. Without it (an older acpmux, or a census that did not ask) ``drafts`` and ``workingBelow``
    /// are unknown, and Update When Idle holds.
    public var idleFactsKnown = false
    /// acpmux's `capabilities.rs` `SESSION_IDLE_FACTS`.
    public static let idleFactsCapability = "session-idle-facts-v1"

    /// The tag key on every Home Chief turn and compactor session (value:
    /// the home id), agreed with the chief lane. Untagged Chief sessions are
    /// known by `chiefNamePrefix` and `chiefCompactorPresetPrefix`.
    public static let chiefTagKey = "cmux.chief"
    public static let chiefNamePrefix = "optchat-"
    public static let chiefCompactorPresetPrefix = "optchat-compact-"

    public init(live: Int = 0, inTurn: Int = 0, inTurnNames: [String] = [], chiefInTurn: Bool = false) {
        self.live = live
        self.inTurn = inTurn
        self.inTurnNames = inTurnNames
        self.chiefInTurn = chiefInTurn
    }

    /// The census of one `_acpmux/sessions` result.
    public static func parse(_ result: [String: Any]) -> AcpmuxSessionCensus {
        var census = AcpmuxSessionCensus()
        var busy: [(startedAt: Double, name: String)] = []
        for summary in summaries(result) {
            let status = summary["status"] as? String ?? ""
            let live = ["ready", "running", "waiting"].contains(status)
            let working = status == "running" || status == "waiting"
            if summary["hasDraft"] as? Bool == true { census.drafts += 1 }
            // Background subagents, background processes or sub-sessions at work with no turn open.
            if summary["workingBelow"] as? Bool == true, !working { census.workingBelow += 1 }
            if isChief(summary) {
                if working { census.chiefInTurn = true }
                continue
            }
            if live { census.live += 1 }
            guard working else { continue }
            census.inTurn += 1
            let startedAt = ((summary["turn"] as? [String: Any])?["startedAt"] as? NSNumber)?.doubleValue ?? .infinity
            busy.append((startedAt, displayName(summary)))
        }
        census.inTurnNames = busy.sorted { $0.startedAt < $1.startedAt }.map(\.name)
        return census
    }

    /// Ids of the Home Chief's sessions: a quit that ends agents keeps them.
    public static func chiefSessionIDs(_ result: [String: Any]) -> [String] {
        summaries(result).filter(isChief).compactMap { $0["sessionId"] as? String }
    }

    static func isChief(_ summary: [String: Any]) -> Bool {
        if let tags = summary["tags"] as? [String: Any], tags[chiefTagKey] != nil { return true }
        if let name = summary["name"] as? String, name.hasPrefix(chiefNamePrefix) { return true }
        if let harness = summary["harness"] as? String, harness.hasPrefix(chiefCompactorPresetPrefix) { return true }
        return false
    }

    private static func summaries(_ result: [String: Any]) -> [[String: Any]] {
        (result["sessions"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
    }

    private static func displayName(_ summary: [String: Any]) -> String {
        for key in ["title", "name", "sessionId"] {
            if let value = summary[key] as? String, !value.isEmpty { return value }
        }
        return ""
    }
}

/// The local acpmux daemon at quit: one census when the dialog opens, and
/// ending its agents for Quit Everything.
public nonisolated struct AcpmuxQuit {
    public nonisolated init() {}
    @concurrent private static func activeSessions(socketPath: String, deadline: Duration,
                                                   requiredCapability: String? = nil) async throws -> sending [[String: Any]] {
        // Negotiate on the list connection: status also samples host pressure
        // and disk, so it must not consume the quit census deadline. An acpmux that lists
        // `requiredCapability` (the idle facts) serves the census filters too: they are older.
        let rows = try await AcpmuxStatusClient.sessionPages(
            socketPath: socketPath,
            params: AcpmuxSessionListGate.localLiveCensus,
            requiredCapability: requiredCapability
                ?? AcpmuxSessionListGate.requiredCapability(fields: AcpmuxSessionListGate.localLiveCensus.keys),
            deadline: deadline
        )
        return rows.filter {
            ($0["peer"] as? String)?.isEmpty != false && ($0["status"] as? String) != "closed"
        }
    }

    private static func result(_ rows: [[String: Any]]) -> [String: Any] { ["sessions": rows] }

    /// Nil when acpmux did not answer within `deadline`, or when it is
    /// shutting down (no usable socket, daemon.lock held): unknown, not
    /// zero. With no daemon, the agent hosts that still hold their lock.
    /// `idleFacts`: ask for the drafts and background work too (Update When Idle); the census says
    /// ``AcpmuxSessionCensus/idleFactsKnown`` only when the daemon serves them.
    @concurrent public static func census(_ environment: AcpmuxEnvironment?, deadline: Duration = .seconds(1),
                                          idleFacts: Bool = false) async -> AcpmuxSessionCensus? {
        guard let environment else {
            // No acpmux: no agent works and no chat keeps a draft there.
            var none = AcpmuxSessionCensus()
            none.idleFactsKnown = true
            return none
        }
        let socket = environment.socketPath
        let socketPresent = FileManager.default.fileExists(atPath: socket)
        AcpmuxQuitProof.recordCensus(home: environment.home, socketPresent: socketPresent)
        guard socketPresent else { return await censusWithoutSocket(environment.home) }
        do {
            var factsKnown = false
            var rows: [[String: Any]]
            if idleFacts {
                do {
                    rows = try await activeSessions(socketPath: socket, deadline: deadline,
                                                    requiredCapability: AcpmuxSessionCensus.idleFactsCapability)
                    factsKnown = true
                } catch AcpmuxStatusClient.Failure.unsupportedFeature {
                    // An older acpmux: its turns still count, its drafts and background work are unknown.
                    rows = try await activeSessions(socketPath: socket, deadline: deadline)
                }
            } else {
                rows = try await activeSessions(socketPath: socket, deadline: deadline)
            }
            let sessions = result(rows)
            AcpmuxQuitProof.remember(chief: Set(AcpmuxSessionCensus.chiefSessionIDs(sessions)), home: environment.home)
            var census = AcpmuxSessionCensus.parse(sessions)
            census.idleFactsKnown = factsKnown
            return census
        } catch AcpmuxStatusClient.Failure.unreachable {
            return await censusWithoutSocket(environment.home)
        } catch {
            return nil
        }
    }

    public enum EndResult: Equatable, Sendable {
        /// No acpmux was running.
        case noDaemon
        /// The daemon ended its agents (except the Chief's) and exited.
        case ended
        /// It did not answer or did not exit in time; the reason says why.
        case failed(String)
        /// A shutdown already started (no usable socket, daemon.lock held):
        /// the agents may still be running until it ends.
        case shutdownInProgress(pid: Int32?)
        /// No daemon, but these agent hosts (not the Chief's) hold their
        /// lock, or their lock cannot be probed.
        case agentsStillRunning([String])
    }

    /// Which sessions an end keeps running. A tag's acpmux keeps the Home
    /// Chief's; the Chief home's own acpmux, where every session is the
    /// Chief's, keeps none, so End Sessions leaves no Chief agent behind.
    public enum Keep: Sendable, Equatable { case chief, nothing }

    /// The session ids an end with `keep` keeps, from `_acpmux/sessions`.
    public static func keptSessions(_ result: [String: Any], keep: Keep) -> [String] {
        keep == .chief ? AcpmuxSessionCensus.chiefSessionIDs(result) : []
    }

    /// Quit Everything: ends every agent except the Home Chief's
    /// (`_acpmux/shutdown endAgents keepSessions`) and waits for the daemon
    /// to exit (kernel exit event, bounded). With no usable socket the
    /// result comes from `AcpmuxQuitProof`, never from the missing socket
    /// alone: a shutdown that already started is `shutdownInProgress`
    /// unless `waitForShutdown` (Retry) sees it end with no agent left.
    @concurrent public static func endAgents(_ environment: AcpmuxEnvironment?, keep: Keep = .chief, waitForShutdown: Bool = false,
                                             within: Duration = .seconds(10)) async -> EndResult {
        guard let environment else { return .noDaemon }
        let socket = environment.socketPath
        guard FileManager.default.fileExists(atPath: socket) else {
            return await withoutSocket(environment.home, keep: keep, waitForShutdown: waitForShutdown, within: within,
                                       socketWasSeenAtCensus: AcpmuxQuitProof.consumeCensusSocket(home: environment.home))
        }
        let status: AcpmuxStatus
        let chief: [String]
        do {
            // A quit bound, not an answer deadline: quit does not wait out a wedged daemon.
            status = try await AcpmuxStatusClient.status(socketPath: socket, deadline: .seconds(2))
            chief = keep == .chief
                ? keptSessions(result(try await activeSessions(socketPath: socket, deadline: .seconds(2))), keep: keep)
                : []
            if keep == .chief { AcpmuxQuitProof.remember(chief: Set(chief), home: environment.home) }
            try await AcpmuxStatusClient.shutdown(socketPath: socket, home: environment.home, reason: "quit: end agents",
                                                  endAgents: true, keepSessions: chief)
        } catch AcpmuxStatusClient.Failure.unreachable {
            // A socket file nobody answers on (a crash leaves one): the locks
            // decide, and a free lock is no daemon. The sighting is spent.
            _ = AcpmuxQuitProof.consumeCensusSocket(home: environment.home)
            return await withoutSocket(environment.home, keep: keep, waitForShutdown: waitForShutdown, within: within)
        } catch {
            return .failed(String(describing: error))
        }
        // The daemon accepted the end: it ended its agents when daemon.lock
        // is free and no non-Chief host lock is held.
        guard await AcpmuxQuitProof.waitForDaemonExit(home: environment.home, within: within) else {
            return .failed("acpmux \(status.pid.map(String.init) ?? "") did not exit")
        }
        // It exits at its own limit with the hosts it signalled last still ending: they get their time before they count.
        let facts = await AcpmuxQuitProof.settled(home: environment.home, chief: Set(chief))
        return AcpmuxQuitProof.decide(facts, chief: Set(chief), daemonExited: true)
    }

    /// No usable socket: the locks decide (`AcpmuxQuitProof`). A Retry
    /// waits (bounded) for a shutdown in progress before it decides. An end
    /// that keeps nothing leaves no Chief host out. After a daemon this quit
    /// saw go, and on a Retry, the hosts still ending get their time first
    /// (`settled`).
    @concurrent static func withoutSocket(_ home: URL, keep: Keep, waitForShutdown: Bool, within: Duration,
                                          socketWasSeenAtCensus: Bool = false) async -> EndResult {
        var exited = false
        if waitForShutdown, AcpmuxQuitProof.read(home: home).daemon != .free {
            exited = await AcpmuxQuitProof.waitForDaemonExit(home: home, within: within)
        }
        let chief = AcpmuxQuitProof.keptChief(home: home, keep: keep)
        // A daemon this quit saw go may have left hosts on their way out, and a Retry asks for another look after a
        // wait; a first ask that saw no daemon reads the locks as they are.
        let waits = exited || socketWasSeenAtCensus || waitForShutdown
        let facts = waits ? await AcpmuxQuitProof.settled(home: home, chief: chief) : AcpmuxQuitProof.read(home: home)
        return AcpmuxQuitProof.decide(facts, chief: chief, daemonExited: exited, socketWasSeenAtCensus: socketWasSeenAtCensus)
    }

    /// The census without a usable socket: unknown (nil) while daemon.lock
    /// is held (a shutdown in progress), else the non-Chief hosts whose lock
    /// is held or unknown.
    @concurrent static func censusWithoutSocket(_ home: URL) async -> AcpmuxSessionCensus? {
        let facts = AcpmuxQuitProof.read(home: home)
        guard facts.daemon == .free else { return nil }
        let chief = AcpmuxQuitProof.keptChief(home: home, keep: .chief)
        return AcpmuxSessionCensus(live: Set(facts.liveHostSessions + facts.unknownHostSessions).subtracting(chief).count)
    }
}
