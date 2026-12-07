import CmuxNextCloud
import CmuxNextCompat
import CmuxNextWakeups
public import Foundation
public import Observation

/// Where each chat runs and how its move to or from Cloud is going, as the chat's header shows it.
/// Swift only carries facts and draws: the move's state machine, its view (labels, budget, what
/// Cancel and Retry offer), Auto's rule, Evacuate's plan and the own-VM pick are Rust's
/// (`cloud_move_place_*`, cmux-tui/crates/cmux-cloud-start-core `moves/place.rs`). This store
/// reports each step of a move to that reducer, keeps its answer per session, and offers the
/// result to `pane.tabState` as `place`.
///
/// An FFI that has no `cloud_move_place_*` op (an app FFI pinned before the lane landed) answers
/// nil: the moves run as before, with no flow to show.
@MainActor @Observable
public final class CloudPlaceFlows {
    /// What a reduced event asks of the app.
    public enum Next: String { case go, stop, ignore }

    /// Who started a move, in the reducer's wire form (`person`, `evacuate`, `{"auto": reason}`).
    public enum Trigger: Equatable {
        case person, evacuate, auto(String)

        var json: Any {
            switch self {
            case .person: "person"
            case .evacuate: "evacuate"
            case .auto(let reason): ["auto": reason]
            }
        }

        /// The invocation argument that carries it (`trigger`): `person`, `evacuate` or `auto:<reason>`.
        public var argument: String {
            switch self {
            case .person: "person"
            case .evacuate: "evacuate"
            case .auto(let reason): "auto:" + reason
            }
        }

        public init(argument: String?) {
            switch argument {
            case "evacuate": self = .evacuate
            case let value? where value.hasPrefix("auto:"): self = .auto(String(value.dropFirst("auto:".count)))
            default: self = .person
            }
        }
    }

    /// What the chat carries, as the app reads it before the move starts (the reducer's `Cargo`).
    public struct Cargo: Equatable {
        public init() {}
        public var turnRunning = false
        public var continuesTurn = false
        /// Nil when the app has no reader for it: the key is left out, never sent as 0.
        public var queued: Int?
        public var hasDraft = false
        public var branch: String?
        /// Nil when the app has no reader for it: the key is left out, never sent as 0.
        public var dirtyFiles: Int?

        var json: [String: Any] {
            var cargo: [String: Any] = ["turnRunning": turnRunning, "continuesTurn": continuesTurn, "hasDraft": hasDraft]
            if let queued { cargo["queued"] = queued }
            if let dirtyFiles { cargo["dirtyFiles"] = dirtyFiles }
            if let branch { cargo["branch"] = branch }
            return cargo
        }
    }

    /// The reducer's op for one request and its reply bytes (`cloud_move_place_reduce`, `_view`); injected by tests.
    public typealias Core = @Sendable (_ operation: String, _ request: Data) -> Data?

    /// Each session's move as the chat draws it (the reducer's `View`, as JSON), set on every step. Keyed cells: a chat's
    /// header observes its own session's view only, so one chat's move step wakes that chat's header, not every one.
    let views = ObservedMap<String, Data>()
    /// Each session's place mode (`local`, `cloud`, `auto`), kept across launches; none is Auto's default off. Keyed cells,
    /// as ``views``: a header reads its own session's mode.
    let modeCells = ObservedMap<String, String>()
    /// Every session's place mode (reads every cell; per chat, ``mode(of:onCloud:)``).
    public var modes: [String: String] { Dictionary(uniqueKeysWithValues: modeCells.entries.map { ($0.key, $0.value) }) }
    /// Each session Keep Running is on for (high priority, `priority::Priority::High`), with when it was turned on (Unix ms,
    /// the slot rule's `litAtMs`: the earliest keeps its slot), kept across launches; none is normal priority.
    public private(set) var priorities: [String: UInt64] = [:]
    /// Sessions whose move landed and whose card has had its moment: the header leaves its `move` out, so a remounted
    /// page never shows a finished move again. The view stays for Evacuate's rows; the next move's begin shows it again.
    /// Keyed cells (true: settled), as ``views``.
    let settled = ObservedMap<String, Bool>()

    /// Each session's flow, as the reducer last returned it.
    @ObservationIgnored private var flows: [String: Data] = [:]
    /// Each session's ``views`` entry, parsed once when it is set: a header, Auto's sweep and the move menu read it per chat.
    @ObservationIgnored private var parsedViews: [String: [String: Any]] = [:]
    /// The control facts last asked of Rust (`cloud_move_place_control`) and its answer per session under them: a header
    /// read with the same facts makes no encode and no FFI call. New facts (a turn, a pin, a plan) drop every answer.
    @ObservationIgnored var controlAsked: (facts: ControlFacts, answers: [String: [String: Any]])?
    /// Each session's last `ComputerStatus`, kept while its facts (`at`, `start`) are the same and no move is in them.
    @ObservationIgnored var statuses: [String: (at: String, start: StartKey?, status: Any?)] = [:]
    /// The kept start a status was made under (``keptStatus(session:place:)``): its revisions and whether it had a start.
    struct StartKey: Equatable { var revision: StartRevision, has: Bool }
    /// Sessions whose hybrid start is being read off the main actor (``readStart(_:stateDir:session:)``).
    @ObservationIgnored var startReads: Set<String> = []
    /// What stops each session's running move (its Task), set by the action that runs it.
    @ObservationIgnored private var stoppers: [String: () -> Void] = [:]
    /// Sessions whose move Cancel stopped: the stop is no failure and offers no Retry.
    @ObservationIgnored private var cancelled: Set<String> = []
    /// Sessions Auto moved to Cloud (so Auto may bring them back; a person's Cloud stays), kept across launches.
    @ObservationIgnored public private(set) var autoMoved: Set<String> = []
    /// Sessions Evacuate moved to Cloud and not back yet (Bring Back All's list with ``autoMoved``), kept across launches.
    @ObservationIgnored public private(set) var evacuated: Set<String> = []
    /// The Cloud machine each chat ran on before a Bring Back to this Mac ended its move-ledger entry, kept across launches:
    /// the next move to Cloud offers it to Rust's own-machine rule (`before`), so a Hybrid round trip resumes that machine
    /// instead of making another. One entry per chat brought back, dropped once a move to Cloud records it in the ledger again.
    @ObservationIgnored public private(set) var lastMachines: [String: String] = [:]
    /// Bumped when ``autoMoved`` or ``evacuated`` changed (a move landed): Evacuate's `canBringBack` is counted again.
    public private(set) var bringBackRevision = 0
    /// The running (or last) Evacuate or Bring Back All; each change of it re-sends the header.
    public internal(set) var evacuation: Evacuation?
    /// Each running move's trigger and direction, to record who moved it once it landed.
    @ObservationIgnored private var started: [String: (auto: Bool, evacuate: Bool, toCloud: Bool)] = [:]
    /// Bumped when every chat's `start` may have changed (another drivers' folder, or a change in it whose session could not be
    /// read); `placeJSON` reads it, so every header re-reads `start`. One session's Show bumps that session's
    /// ``sessionStartRevisions`` instead, so only its header re-reads.
    public private(set) var startRevision = 0
    /// Each session's own start revision, bumped once per Show its driver renames into the folder (keyed cells: one chat's
    /// Show wakes that chat's header only).
    let sessionStartRevisions = ObservedMap<String, Int>()
    /// Bumped once per AutoSize row the Cloud wire added (``autoSize(frame:team:)``); `placeJSON` reads it, so the header
    /// re-reads `autosize`.
    public private(set) var autoSizeRevision = 0
    /// The cmux-tui sessions folder (`CMUX_TUI_STATE_DIR`) the hybrid start drivers write under; nil reads no `start`.
    @ObservationIgnored var startState: URL?
    /// Each session's `start` as of a revision, so a header read costs one FFI read per Show, not per read.
    @ObservationIgnored var starts: [String: (revision: StartRevision, start: Any?)] = [:]
    /// Off-main start reads that landed, counted (tests wait on it); not observed: ``landedStarts`` wakes the one header.
    @ObservationIgnored public internal(set) var startsLanded = 0
    /// Each session's landed start reads that changed what its header shows (keyed cells): `placeJSON` reads its own session's.
    let landedStarts = ObservedMap<String, Int>()
    /// The `evacuate` every chat header shows, made once per change of what it reads (``CloudPlaceDriver/evacuateJSON()``),
    /// never once per header; written only when it differs.
    public internal(set) var evacuateShown: Data?
    @ObservationIgnored private var startWatch: Task<Void, Never>?
    @ObservationIgnored let core: Core
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let modesKey: String
    @ObservationIgnored private let clock: @Sendable () -> UInt64
    /// How long a landed move's card stays in the header after its work ended (the page's own linger, `MoveProgress.tsx`).
    @ObservationIgnored private let liveLinger: Duration
    /// Each chat's pending linger (``finished(_:)``); dropped once it fires.
    @ObservationIgnored private var lingers: [String: DemandTimer] = [:]

    public init(defaults: UserDefaults = .standard, key: String = "cmux.cloud.placeModes", core: Core? = nil, clock: (@Sendable () -> UInt64)? = nil,
                liveLinger: Duration = .milliseconds(2500)) {
        self.defaults = defaults
        self.liveLinger = liveLinger
        modesKey = key
        self.core = core ?? { operation, request in CloudStartCore().callData(operation, request) }
        self.clock = clock ?? { UInt64(ProcessInfo.processInfo.systemUptime * 1000) }
        if let kept = defaults.stringArray(forKey: key + ".autoMoved") { autoMoved = Set(kept) }
        if let kept = defaults.stringArray(forKey: key + ".evacuated") { evacuated = Set(kept) }
        // main-actor-ok: read once at launch; one session id and one short word per chat the person picked a mode for.
        if let data = defaults.data(forKey: key), let kept = try? JSONDecoder().decode([String: String].self, from: data) {
            for (session, mode) in kept { modeCells[session] = mode }
        }
        // main-actor-ok: read once at launch; one session id and a timestamp per chat with Keep Running on.
        if let data = defaults.data(forKey: key + ".priority"), let kept = try? JSONDecoder().decode([String: UInt64].self, from: data) { priorities = kept }
        // main-actor-ok: read once at launch; one session id and machine id per chat brought back from Cloud.
        if let data = defaults.data(forKey: key + ".lastMachine"), let kept = try? JSONDecoder().decode([String: String].self, from: data) { lastMachines = kept }
    }

    /// This computer's own name, as the move names the place it leaves or reaches.
    public nonisolated static var thisMac: String { MacName().hostName() }

    /// Milliseconds on the monotonic clock every event of a flow is stamped with.
    public var nowMs: UInt64 { clock() }

    // MARK: Modes

    /// Whether Auto (AutoCloud) may be picked and run. AutoCloud is gated behind `labs.autoCloud` until launch: the app
    /// answers from that flag (CloudHandlers+Move.swift); off, a kept Auto pick reads as where its chat runs and no new
    /// one is recorded. A store with no app (tests) allows it.
    @ObservationIgnored public var autoAllowed: @MainActor () -> Bool = { true }

    /// The mode the person picked; a chat with none runs where it is (a chat on Cloud reads Cloud, never Local).
    public func mode(of session: String, onCloud: Bool = false) -> String {
        let here = onCloud ? "cloud" : "local"
        guard let picked = modeCells[session] else { return here }
        // AutoCloud is gated behind labs.autoCloud until launch: a kept Auto pick reads as where the chat runs.
        return picked == "auto" && !autoAllowed() ? here : picked
    }

    public func setMode(_ mode: String, of session: String) {
        guard ["local", "cloud", "auto"].contains(mode), mode != "auto" || autoAllowed(), modeCells[session] != mode else { return }
        modeCells[session] = mode
        // main-actor-ok: on the person's pick; one session id and one short word per chat the person picked a mode for.
        if let data = try? JSONEncoder().encode(modes) { defaults.set(data, forKey: modesKey) }
    }

    /// The chat's priority as the slot rule reads it: `high` with Keep Running on, else `normal`.
    public func priority(of session: String) -> String { priorities[session] == nil ? "normal" : "high" }

    /// `chatPriority.set`: Keep Running on (`high`) or off (`normal`); turning it on again keeps its first time.
    public func setPriority(_ priority: String, of session: String, nowMs: UInt64 = UInt64(Date().timeIntervalSince1970 * 1000)) {
        switch priority {
        case "high" where priorities[session] == nil: priorities[session] = nowMs
        case "normal" where priorities[session] != nil: priorities[session] = nil
        default: return
        }
        // main-actor-ok: on the person's toggle; one session id and a timestamp per chat with Keep Running on.
        if let data = try? JSONEncoder().encode(priorities) { defaults.set(data, forKey: modesKey + ".priority") }
    }

    // MARK: The machine a chat ran on

    /// A Bring Back of `session` (its id on this Mac) committed off `machineID`: kept for the chat's next move to Cloud.
    public func rememberMachine(_ machineID: String, for session: String) {
        guard lastMachines[session] != machineID else { return }
        lastMachines[session] = machineID
        saveLastMachines()
    }

    /// The machine `session` ran on before it was brought back, when it was.
    public func lastMachine(of session: String) -> String? { lastMachines[session] }

    /// The move ledger names the chat's machine again (a move to Cloud committed): this one is no longer needed.
    public func forgetMachine(of session: String) {
        guard lastMachines.removeValue(forKey: session) != nil else { return }
        saveLastMachines()
    }

    private func saveLastMachines() {
        // main-actor-ok: on a committed move; one session id and machine id per chat brought back from Cloud.
        if let data = try? JSONEncoder().encode(lastMachines) { defaults.set(data, forKey: modesKey + ".lastMachine") }
    }

    // MARK: Reporting a move

    /// The move starts at `preflight`.
    @discardableResult
    public func begin(session: String?, toCloud: Bool, trigger argument: String?, from: String, to: String, cargo: Cargo = .init()) -> Next {
        begin(session: session, toCloud: toCloud, trigger: Trigger(argument: argument), from: from, to: to, cargo: cargo)
    }

    @discardableResult
    public func begin(session: String?, toCloud: Bool, trigger: Trigger, from: String, to: String, cargo: Cargo = .init()) -> Next {
        guard let session else { return .go }
        flows[session] = nil
        cancelled.remove(session)
        settled[session] = nil
        started[session] = (auto: { if case .auto = trigger { true } else { false } }(), evacuate: trigger == .evacuate, toCloud: toCloud)
        return report(session, ["event": "begin", "session": session, "direction": toCloud ? "toCloud" : "toLocal", "trigger": trigger.json,
                                "from": from, "to": to, "cargo": cargo.json, "atMs": nowMs])
    }

    /// `step` starts (the steps before it are done). `kept` is where the step it leaves spent its time (``phases(_:_:_:)``).
    @discardableResult
    public func step(_ session: String?, _ step: String, kept: (step: String, phases: [String: Int]?)? = nil) -> Next {
        if let kept { phases(session, kept.step, kept.phases) }
        return session.map { report($0, ["event": "step", "step": step, "atMs": nowMs]) } ?? .go
    }

    /// Where `step`'s time went (its CLI's ``CloudMoveCLI/Answer/phases``), kept with the step in the view's `steps`.
    public func phases(_ session: String?, _ step: String, _ phases: [String: Int]?) {
        guard let session, let phases, !phases.isEmpty else { return }
        _ = report(session, ["event": "phases", "step": step, "phases": phases])
    }

    /// The machine got its name.
    @discardableResult
    public func target(_ session: String?, to name: String) -> Next { session.map { report($0, ["event": "target", "to": name]) } ?? .go }

    /// The chat runs on the new place.
    @discardableResult
    public func live(_ session: String?) -> Next {
        guard let session else { return .go }
        if let kind = started.removeValue(forKey: session) {
            let before = (autoMoved, evacuated)
            // Auto may bring back only what Auto moved; a person's move either way ends that.
            if kind.auto && kind.toCloud { autoMoved.insert(session) } else { autoMoved.remove(session) }
            defaults.set(Array(autoMoved), forKey: modesKey + ".autoMoved")
            if kind.toCloud && kind.evacuate { evacuated.insert(session) } else { evacuated.remove(session) }
            defaults.set(Array(evacuated), forKey: modesKey + ".evacuated")
            if before != (autoMoved, evacuated) { bringBackRevision &+= 1 }
        }
        return report(session, ["event": "live", "atMs": nowMs])
    }

    @discardableResult
    public func failed(_ session: String?, reason: String) -> Next {
        guard let session else { return .go }
        started[session] = nil
        return report(session, ["event": "failed", "reason": reason, "atMs": nowMs])
    }

    /// A move the app refused before its first step (no chat there, a chat that cannot move yet): its flow begins and fails at
    /// once, so the chat shows the failure and its Retry instead of the mode it asked for with nothing moving.
    public func refused(_ session: String, toCloud: Bool, trigger: Trigger, reason: String) {
        begin(session: session, toCloud: toCloud, trigger: trigger, from: toCloud ? Self.thisMac : "", to: toCloud ? "" : Self.thisMac)
        failed(session, reason: reason)
    }

    /// The next step of the move. Throws ``CancellationError`` when the reducer says stop (a Cancel it honours at this boundary), for
    /// steps before the chat lands; once the chat committed, use ``step(_:_:kept:)``, which never stops the move.
    public func advance(_ session: String?, _ step: String, kept: (step: String, phases: [String: Int]?)? = nil) throws {
        try Task.checkCancellation()
        guard let session else { return }
        guard self.step(session, step, kept: kept) != .stop else {
            cancelled.insert(session)
            throw CancellationError()
        }
    }

    /// The person pressed Cancel. When the reducer says `stop`, the move's Task is cancelled (the child
    /// processes die with it) and the chat stays where it was; past the last cancellable step the move finishes.
    @discardableResult
    public func cancel(_ session: String) -> Next {
        let next = report(session, ["event": "cancel", "atMs": nowMs])
        if next == .stop {
            cancelled.insert(session)
            stoppers[session]?()
        }
        return next
    }

    /// Whether Cancel ended the session's move (its stop shows no failure and keeps no Retry).
    public func wasCancelled(_ session: String?) -> Bool { session.map { cancelled.contains($0) } ?? false }

    /// Registers what stops the session's move; ends with ``finished(_:)``.
    public func onCancel(_ session: String?, _ stop: @escaping () -> Void) { if let session { stoppers[session] = stop } }

    /// The move's work ended (any way): its stopper goes. A move that landed leaves the header once its card has shown it
    /// (``settled``); a failed or cancelled one stays, with its Retry, until the next move begins.
    public func finished(_ session: String?) {
        guard let session else { return }
        stoppers[session] = nil
        started[session] = nil
        cancelled.remove(session)
        guard state(of: session) == "live" else { return }
        // One linger per chat: it settles the card unless the chat's next move runs (or failed) by then.
        let linger = lingers[session] ?? DemandTimer(owner: "cloudPlace.liveLinger")
        lingers[session] = linger
        linger.schedule(after: liveLinger) { @MainActor [weak self] in
            guard let self else { return }
            self.lingers[session] = nil
            guard self.state(of: session) == "live" else { return }
            self.settled[session] = true
        }
    }

    /// Whether a flow of `session` is moving now (the reducer's own state, read from the kept view).
    public func isMoving(_ session: String) -> Bool { state(of: session) == "moving" }

    /// The session's view state (`moving`, `live`, `failed`, `cancelled`), nil with no flow.
    public func state(of session: String) -> String? {
        _ = views[session] // observed: a new view re-reads the state
        return parsedViews[session]?["state"] as? String
    }

    /// The session's last move as Rust's reducer drew it (its `View`: `state`, `step`, `elapsedMs` and `steps`, each finished
    /// step's ms), a landed one too: a settled card leaves only the header, not this. Nil with no move kept. `cloud.place.get`
    /// answers it, for the move journey probe's per-step times (`move_stages_ms`), which no move action's answer carries.
    public func moveView(of session: String) -> Any? {
        _ = views[session] // observed
        return parsedViews[session]
    }

    /// Drops the session's flow and view (a Live move's card goes once the chat shows it).
    public func clear(_ session: String) {
        flows[session] = nil
        views[session] = nil
        parsedViews[session] = nil
    }

    private func report(_ session: String, _ event: [String: Any]) -> Next {
        var request: [String: Any] = ["event": event]
        // main-actor-ok: one chat's move reducer state, a fixed-shape object of a few hundred bytes.
        if let flow = flows[session], let object = try? JSONSerialization.jsonObject(with: flow) { request["flow"] = object }
        // main-actor-ok: the same one chat's flow plus one event.
        guard let body = try? JSONSerialization.data(withJSONObject: request), let reply = core("cloud_move_place_reduce", body),
              // main-actor-ok: the reducer's answer, that chat's next flow and one word.
              let answer = try? JSONSerialization.jsonObject(with: reply) as? [String: Any] else { return .go }
        // The reducer answers `"flow": null` for an event with no move to fold into (it ignored it): keep what
        // was there. `data(withJSONObject:)` raises an uncatchable exception on a bare NSNull (review of #51824, F1).
        guard let flow = answer["flow"] as? [String: Any], JSONSerialization.isValidJSONObject(flow),
              // main-actor-ok: one chat's move reducer state, a fixed-shape object of a few hundred bytes.
              let kept = try? JSONSerialization.data(withJSONObject: flow) else {
            return (answer["next"] as? String).flatMap(Next.init(rawValue:)) ?? .go
        }
        flows[session] = kept
        let nowMs = nowMs
        // main-actor-ok: one chat's move reducer state, a fixed-shape object of a few hundred bytes and a clock reading.
        if let viewRequest = try? JSONSerialization.data(withJSONObject: ["flow": flow, "nowMs": nowMs] as [String: Any]),
           let view = core("cloud_move_place_view", viewRequest) {
            // main-actor-ok: one chat's view, a fixed-shape object of a few hundred bytes, parsed once per step, not per read.
            parsedViews[session] = try? JSONSerialization.jsonObject(with: view) as? [String: Any]
            views[session] = view
        }
        return (answer["next"] as? String).flatMap(Next.init(rawValue:)) ?? .go
    }

    // MARK: A hybrid start's state (RFD 0078 "the start")

    /// Reads each chat's hybrid start from the drivers under `state` (Rust's `cloud_hybrid_start`), re-read
    /// once per Show: a driver renames its `<session>.show` into `hybrid-start/` after each one, so a folder
    /// watch there wakes once per state and nothing polls.
    /// A folder event names no file, so each one lists the folder's `<session>.show` files off the main actor and bumps the
    /// revision of only the sessions whose Show was replaced (``startsChanged(_:)``): one chat's Show wakes that chat's header.
    public func watchStarts(state: URL?) {
        guard state != startState || (state != nil && startWatch == nil) else { return }
        startState = state
        startWatch?.cancel()
        startWatch = nil
        startRevision &+= 1 // what was read under another folder (or none) is stale
        guard let state else { return }
        // The drivers' folder sits beside the sessions folder (cmux-cloud-start-core `hybrid_show`).
        let folder = state.deletingLastPathComponent().appending(path: "hybrid-start", directoryHint: .isDirectory)
        // A Show renamed in after this and before the first listing is newer than this: that listing counts it as changed.
        let armedAt = Date()
        // task-owner: the drivers' folder watch of this state folder; cancelled when the folder changes or the store goes.
        startWatch = Task { @MainActor [weak self] in
            let events = await FolderChanges(folders: [folder]).events()
            var listing = await Self.showListing(folder, since: [:], newerThan: armedAt)
            self?.startsChanged(listing.changed)
            for await _ in events {
                listing = await Self.showListing(folder, since: listing.shows, newerThan: nil)
                guard let self else { return }
                startsChanged(listing.changed)
            }
        }
    }

    /// The hybrid start of `sessions` changed (their driver renamed a new Show in): their headers re-read `start`. Nil: a
    /// change whose session could not be read, and every header re-reads.
    func startsChanged(_ sessions: Set<String>?) {
        guard let sessions else { startRevision &+= 1; return }
        for session in sessions { sessionStartRevisions[session] = (sessionStartRevisions[session] ?? 0) &+ 1 }
    }

    /// One `<session>.show` file as listed: which file it is now (a Show is replaced by a rename) and the session it names.
    nonisolated struct ShowFile: Equatable, Sendable { var inode: UInt64, modified: Date?, size: UInt64, session: String? }

    /// The folder's `.show` files, and the sessions whose Show is new, replaced or gone since `before` (or, for a file `before`
    /// does not hold, modified at or after `newerThan`); nil when one of them names no session. Off the main actor: a listing
    /// and one short read per changed file.
    @concurrent nonisolated static func showListing(_ folder: URL, since before: [String: ShowFile], newerThan: Date?) async
        -> (shows: [String: ShowFile], changed: Set<String>?) {
        let manager = FileManager.checked
        let names = ((try? manager.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".show") }
        var shows: [String: ShowFile] = [:]
        var changed: Set<String>? = []
        for name in names {
            guard let attributes = try? manager.attributesOfItem(atPath: folder.appending(path: name).path) else { continue }
            var file = ShowFile(inode: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0, modified: attributes[.modificationDate] as? Date,
                                size: (attributes[.size] as? NSNumber)?.uint64Value ?? 0, session: nil)
            if let kept = before[name], kept.inode == file.inode, kept.modified == file.modified, kept.size == file.size {
                shows[name] = kept
                continue
            }
            file.session = showSession(folder.appending(path: name))
            shows[name] = file
            let fresh = before[name] != nil || newerThan.map { armed in file.modified.map { modified in modified >= armed } ?? true } ?? true
            guard fresh else { continue }
            if let session = file.session { changed?.insert(session) } else { changed = nil }
        }
        for (name, gone) in before where shows[name] == nil {
            if let session = gone.session { changed?.insert(session) } else { changed = nil }
        }
        return (shows, changed)
    }

    /// The session a Show line names (`{"show": {"session", ...}}`, cmux-cloud-start-core `hybrid_show::show_line`).
    nonisolated static func showSession(_ file: URL) -> String? {
        guard let data = try? Data(blockingContentsOf: file),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return (object["show"] as? [String: Any])?["session"] as? String
    }

    // MARK: The chat's place, for pane.tabState

    /// `place: {mode, at, cloudName?, move?, blocked?, holders?, keep?, start?}` for the chat header, as JSON; nil with no session.
    /// `blocked`, `holders` and `keep` (Keep Running's lit, used, total, waiting) are Rust's answer (`cloud_move_place_control`, `priority::control`) to `control`'s facts.
    /// `starts`: the sessions folder whose hybrid start drivers say `start` (watched from the first read on).
    /// `machine`: the chat's machine id, whose AutoSize rows (RFD 0080 piece 4) `place.autosize` carries with
    /// `cmux.cloud.autosizeRows` on (default off); nil carries none.
    /// `modes`: the choices its control offers (`CmuxConfigSnapshot.placeModes`); nil leaves them out.
    public func placeJSON(session: String?, onCloud: Bool, cloudName: String?, control: ControlFacts? = nil, starts state: URL? = nil,
                          machine: String? = nil, modes offered: [String]? = nil) -> Data? {
        if let state { watchStarts(state: state) }
        guard let session else { return nil }
        var place: [String: Any] = ["mode": mode(of: session, onCloud: onCloud), "at": onCloud ? "cloud" : "local"]
        if let offered { place["modes"] = offered }
        if let cloudName { place["cloudName"] = cloudName }
        _ = views[session] // observed: a new view re-sends the header
        if settled[session] != true, let move = parsedViews[session] { place["move"] = move }
        if let control, let answer = controlAnswer(session: session, control: control) {
            if let blocked = answer["blocked"] { place["blocked"] = blocked }
            if let holders = answer["holders"] { place["holders"] = holders }
            if let keep = answer["keep"] { place["keep"] = keep }
        }
        if let start = start(of: session) { place["start"] = start }
        if let status = keptStatus(session: session, place: place) { place["status"] = status }
        // The chat's AutoSize rows, off unless the person turns them on (`defaults write … cmux.cloud.autosizeRows -bool YES`).
        if let machine, defaults.bool(forKey: "cmux.cloud.autosizeRows"), let rows = autoSizeRows(machine: machine) { place["autosize"] = rows }
        // main-actor-ok: this one chat's header place; the order is read: AgentPaneHeaderState compares placeData bytes.
        return try? JSONSerialization.data(withJSONObject: place, options: [.sortedKeys])
    }

    /// The chat's one `ComputerStatus` (RFD 0080's status line and popover rows), as Rust folds `place`'s `at`, `move` and
    /// `start` (`cloud_computer_status_live`), with the app's two clocks while a move is in it; nil when Rust answers nothing.
    func computerStatus(session: String, place: [String: Any]) -> Any? {
        var facts: [String: Any] = ["session": session]
        for key in ["at", "move", "start"] { if let value = place[key] { facts[key] = value } }
        // A move is stamped on `nowMs` (uptime); the page counts on Unix ms. Rust puts the stamps on Unix ms.
        if facts["move"] != nil { facts["clock"] = ["monoMs": nowMs, "wallMs": UInt64(Date().timeIntervalSince1970 * 1000)] }
        // main-actor-ok: the chat's at, move and start facts, three small objects, once per header read.
        guard JSONSerialization.isValidJSONObject(facts), let request = try? JSONSerialization.data(withJSONObject: facts),
              let reply = core("cloud_computer_status_live", request) else { return nil }
        // main-actor-ok: Rust's one ComputerStatus for this chat (a status line and a few popover rows).
        return try? JSONSerialization.jsonObject(with: reply)
    }

    /// One Cloud wire frame for Rust's AutoSize feed (`cloud_autosize_frame`), which keeps every chat's AutoSize rows by
    /// machine record; a row added bumps ``autoSizeRevision``.
    public func autoSize(frame: Data, team: String?) {
        guard let request = Self.autoSizeFrameRequest(frame, team: team),
              let reply = core("cloud_autosize_frame", request), Self.autoSizeAdded(reply) else { return }
        autoSizeRevision &+= 1
    }

    /// `{frame, team?}` for `cloud_autosize_frame`; nil for a frame that is not JSON.
    nonisolated static func autoSizeFrameRequest(_ frame: Data, team: String?) -> Data? {
        guard let object = try? JSONSerialization.jsonObject(with: frame) else { return nil }
        var ask: [String: Any] = ["frame": object]
        if let team { ask["team"] = team }
        guard JSONSerialization.isValidJSONObject(ask) else { return nil }
        return try? JSONSerialization.data(withJSONObject: ask)
    }

    /// Whether Rust's `{added, machine?}` added a row.
    nonisolated static func autoSizeAdded(_ reply: Data) -> Bool {
        (try? JSONSerialization.jsonObject(with: reply) as? [String: Any])?["added"] as? Bool == true
    }

    /// The AutoSize rows of `machine` (`cloud_autosize_chat`, ``autosize_row::Row`` each, oldest first); nil for none.
    func autoSizeRows(machine: String) -> [Any]? {
        _ = autoSizeRevision // observed: a new row re-reads the header
        guard let request = Self.autoSizeChatRequest(machine), let reply = core("cloud_autosize_chat", request) else { return nil }
        return Self.autoSizeRows(reply)
    }

    /// `{machine}` for `cloud_autosize_chat`.
    nonisolated static func autoSizeChatRequest(_ machine: String) -> Data? {
        try? JSONSerialization.data(withJSONObject: ["machine": machine])
    }

    /// The `rows` of Rust's `cloud_autosize_chat` answer; nil for none.
    nonisolated static func autoSizeRows(_ reply: Data) -> [Any]? {
        guard let answer = try? JSONSerialization.jsonObject(with: reply) as? [String: Any],
              let rows = answer["rows"] as? [Any], !rows.isEmpty else { return nil }
        return rows
    }
}
