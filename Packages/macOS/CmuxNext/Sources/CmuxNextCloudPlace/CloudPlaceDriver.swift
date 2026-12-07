public import CmuxNextCloud
import CmuxNextCompat
import CmuxNextWakeups
public import Foundation

/// One chat as the place controls see it, read by the app (``CloudPlaceHost``).
public struct CloudPlaceChat: Sendable {
    public var id: String, session: String, title: String, onCloud: Bool, turnRunning: Bool, turnStartedAtMs: Double?, moving: Bool
    /// The prompts waiting behind its turn, as acpmux counts them (the summary's `queued`); 0 from an acpmux that names none.
    public var queued: Int
    public init(id: String, session: String, title: String = "", onCloud: Bool, turnRunning: Bool, turnStartedAtMs: Double?, moving: Bool, queued: Int = 0) {
        self.id = id; self.session = session; self.title = title; self.onCloud = onCloud; self.turnRunning = turnRunning
        self.turnStartedAtMs = turnStartedAtMs; self.moving = moving; self.queued = queued
    }
}

/// What the page knows of a chat's cargo, sent with `chatPlace.set` or `chatMove.retry`: it overrides the app's own read for that move.
public struct CloudPlaceClaims: Sendable, Equatable {
    public var queued: Int?, hasDraft: Bool?
    public init(queued: Int? = nil, hasDraft: Bool? = nil) { self.queued = queued; self.hasDraft = hasDraft }
}

/// Where a move to Cloud lands.
public enum CloudPlaceMachine: Sendable { case reuse(String), create }

/// A Cloud machine as the own-VM rule reads it.
public struct CloudPlaceOwnMachine: Encodable, Sendable {
    public var id: String, sessions: [String], gone: Bool
    public init(id: String, sessions: [String], gone: Bool) { self.id = id; self.sessions = sessions; self.gone = gone }
}

/// A move the app was asked to run (``CloudPlaceHost/placeRun(_:toCloud:machine:trigger:claims:)``).
public enum CloudPlaceRun {
    /// The app refused it at once (no chat there, a chat that cannot move yet), with why: nothing moved.
    case refused(String)
    /// It started; awaiting this returns when it ends.
    case started(@MainActor () async -> Void)
}

/// Why a place action started no move.
public nonisolated enum CloudPlaceRefusal: Error, Equatable {
    /// The chat's move runs already: a second never starts beside it.
    case moving
    /// An Evacuate or Bring Back All runs already: a second never starts beside it (its progress and Cancel are the first's).
    case bulkRunning
    /// The app refused it at once, with why (the chat's flow shows it failed, with Retry).
    case refused(String)
}

/// The Cloud identity a move creates machines under: the account, its team and the Cloud it signed in to.
public struct CloudPlaceIdentity: Equatable, Sendable {
    public var user: String?, team: String?, cloud: String
    public init(user: String?, team: String?, cloud: String) { self.user = user; self.team = team; self.cloud = cloud }
    /// The account, team and Cloud `auth` is signed in to now; nil signed out.
    @MainActor public init?(signedIn auth: CloudAuth) { guard auth.isSignedIn else { return nil }; self.init(user: auth.user?.id, team: auth.teamID, cloud: auth.configuration.apiBaseURL.absoluteString) }
}

/// What the app supplies: its chats, how it runs a move, and what its ledger knows. Everything else is here.
@MainActor
public protocol CloudPlaceHost: AnyObject {
    /// Every chat the app shows that may move: local ones, and Cloud ones a move from this Mac put there.
    func placeChats() -> [CloudPlaceChat]
    /// Starts the chat's move (to Cloud on `machine`, or back) as the app's move actions do: refused at once, or started.
    /// `claims` (when the move is a person's from the page) override the cargo the app reads.
    func placeRun(_ chat: CloudPlaceChat, toCloud: Bool, machine: CloudPlaceMachine?, trigger: CloudPlaceFlows.Trigger, claims: CloudPlaceClaims) -> CloudPlaceRun
    /// The sessions of the chats a move from this Mac put on Cloud machines and not brought back (the ledger).
    func placeCloudSessions() -> [String]
    /// The machine this session was moved to before, and the machines with the sessions each holds.
    func placeOwnFacts(_ session: String) -> (before: String?, machines: [CloudPlaceOwnMachine])
    /// Calls `handler` with the session of every turn that ends.
    func placeOnTurnEnded(_ handler: @escaping @MainActor (String) -> Void)
    /// The Cloud account and team active now; nil signed out. A bulk run is bound to the one it started under.
    func placeIdentity() -> CloudPlaceIdentity?
    /// What a bulk run's chats that never started say when the Cloud account or team changed under it.
    func placeIdentityChangedReason() -> String
    /// The daemon's host budget verdict (`_acpmux/status` `host_pressure`, raw JSON), the one source of memory pressure
    /// and battery for Auto; nil when no daemon answered. A pass runs every 30 s at most, so a daemon that does not answer
    /// in 5 s leaves memory and battery unknown that pass.
    func placeVerdict() async -> Data?
    /// Appends one line to this build's `auto-shadow.jsonl`: what Auto would do for the verdict alone.
    func placeShadow(_ line: String)
}

/// The chat place controls' runs and Auto: Swift draws and calls, Rust decides (`cloud_move_place_*`).
@MainActor
public final class CloudPlaceDriver {
    public let place: CloudPlaceFlows
    private let host: (any CloudPlaceHost)?  // the app's adapter holds services unowned: no cycle
    private var signals: CloudAutoSignals?
    /// The next re-read while an Auto chat exists; none is scheduled when no chat is on Auto.
    private let tick = DemandTimer(owner: "CloudPlaceDriver.tick")
    /// When each session's last turn ended (for the rule's idle time).
    private var turnEnded: [String: UInt64] = [:]
    /// Sessions whose move this driver started and that has not ended (a person's, Auto's or Evacuate's).
    private var running: Set<String> = []
    /// A pass is waiting on the daemon's verdict; a wake meanwhile asks for one more pass after it.
    private var evaluating = false
    /// The one tracking of `evacuate` for every header (``evacuateJSON()``).
    private let evacuateTracking = SingleArmedTracking()
    private var again = false

    /// How often Auto reads again with no change to wake it.
    static let interval: TimeInterval = 30

    /// Evacuate's plan (Rust's `cloud_move_place_evacuate`); a test supplies its own.
    var planBulk: (BulkRequest) -> BulkPlan? = { CloudMoveCore().call("place_evacuate", $0, as: BulkPlan.self) }

    public init(place: CloudPlaceFlows, host: any CloudPlaceHost) { self.place = place; self.host = host }

    /// Why `chatPlace.set` to Auto starts nothing while AutoCloud is gated off (`labs.autoCloud`).
    public nonisolated static let autoCloudUnavailable = "AutoCloud is not available yet."

    private func chat(_ id: String) -> CloudPlaceChat? { host?.placeChats().first { $0.id == id } }

    /// The chats an action's `sessions` names (comma-joined, as the pane forwards them); none when it names none.
    public static func named(_ raw: String?) -> [String]? { raw.map { $0.split(separator: ",").map(String.init) } }

    /// A chat-list row names exactly one chat; the composer's controls name none and act on the tab's own chat.
    public static func row(_ named: [String]?) -> String? { named?.count == 1 ? named?.first : nil }

    /// The chat an action names: a chat-list row's session when it named one, else the tab's own chat.
    private func chat(tab: String?, session: String?) -> CloudPlaceChat? {
        if let session { return host?.placeChats().first { $0.session == session } }
        return tab.flatMap(chat(_:))
    }

    // MARK: Actions

    /// `chatPlace.set`: records the mode, and moves the chat where it puts it now (Cloud: its own VM; Local: back).
    /// Returns why the move it needs did not start (its flow shows that failure, with Retry); nil when it started or none was needed.
    @discardableResult
    public func setMode(_ mode: String, tab: String?, session: String? = nil, claims: CloudPlaceClaims = .init()) -> CloudPlaceRefusal? {
        guard ["local", "cloud", "auto"].contains(mode), let chat = chat(tab: tab, session: session) else { return nil }
        // AutoCloud is gated behind labs.autoCloud until launch (``CloudPlaceFlows/autoAllowed``).
        if mode == "auto" && !place.autoAllowed() { return .refused(CloudPlaceDriver.autoCloudUnavailable) }
        // A chat mid-move keeps its mode and its move (Cancel stops that): any mode picked now would either start a move beside
        // it or be recorded while the running move lands the chat elsewhere (Local picked while it moves to Cloud).
        if busy(chat) { return .moving }
        place.setMode(mode, of: chat.session)
        switch mode {
        case "cloud" where !chat.onCloud: return move(chat, toCloud: true, trigger: .person, claims: claims)
        case "local" where chat.onCloud: return move(chat, toCloud: false, trigger: .person, claims: claims)
        case "auto": evaluate()
        default: break
        }
        return nil
    }

    /// `chatPriority.set`: Keep Running on (`high`) or off (`normal`) for the chat. Whether it holds a slot, waits for
    /// one or moves first when this Mac goes away is Rust's slot rule (`priority::view`, `leave_order`) on the next read.
    /// `chatPriority.set`: Keep Running on (`high`) or off (`normal`); any other value is refused, with why.
    public func setPriority(_ priority: String?, tab: String?, session: String? = nil) -> CloudPlaceRefusal? {
        guard let priority, ["high", "normal"].contains(priority) else { return .refused("priority must be high or normal") }
        if let chat = chat(tab: tab, session: session) { place.setPriority(priority, of: chat.session) }
        return nil
    }

    /// `chatMove.cancel`: the reducer decides whether the move stops (through `sync`) or finishes.
    public func cancel(tab: String?, session: String?) {
        guard let session = session ?? tab.flatMap(chat(_:))?.session else { return }
        place.cancel(session)
    }

    /// `chatMove.retry`: the chat's move again, as the person's, to the machine its first try was for (its own VM:
    /// Rust's `own_machine` again, never whichever machine a nil would pick).
    /// Returns why the move did not start, as ``setMode(_:tab:session:claims:)`` does.
    @discardableResult
    public func retry(tab: String?, session: String? = nil, claims: CloudPlaceClaims = .init()) -> CloudPlaceRefusal? {
        guard let chat = chat(tab: tab, session: session) else { return nil }
        return move(chat, toCloud: !chat.onCloud, trigger: .person, claims: claims)
    }

    /// `cloudEvacuate`: every local chat (or the named ones) to its own VM, as many at once as Rust's plan says.
    /// Refused (``CloudPlaceRefusal/bulkRunning``) while an Evacuate or Bring Back All runs.
    @discardableResult
    public func evacuate(sessions named: [String]?) -> CloudPlaceRefusal? { bulk(toCloud: true, sessions: named) }

    /// `cloudBringBackAll`: the chats Evacuate or Auto put on Cloud (or the named ones) back to this Mac, planned and run like Evacuate.
    @discardableResult
    public func bringBackAll(sessions named: [String]?) -> CloudPlaceRefusal? {
        bulk(toCloud: false, sessions: named ?? place.canBringBack(among: host?.placeCloudSessions() ?? []))
    }

    /// `cloudEvacuate.cancel`: no queued chat starts, and each running move is cancelled as its Cancel (the reducer says whether it stops).
    public func cancelEvacuation() {
        for session in place.stopEvacuation() { place.cancel(session) }
    }

    /// `evacuate` for pane.tabState (``CloudPlaceFlows/evacuateJSON(canBringBack:)``): the same for every chat, so it is made
    /// once per change of what it reads (the run, its rows' views, ``CloudPlaceFlows/bringBackRevision``) and kept in
    /// ``CloudPlaceFlows/evacuateShown``, which every header reads; never made once per header.
    public func evacuateJSON() -> Data? {
        if evacuateTracking.armings == 0 { refreshEvacuate() }
        return place.evacuateShown
    }

    /// Makes `evacuate` again, tracked: a change of what it read makes it again (one hop), and a different answer is written once.
    private func refreshEvacuate() {
        let place = place, host = host
        let data = evacuateTracking.track(shape: [], {
            _ = place.bringBackRevision // observed: a landed move changes what Bring Back All may take
            return place.evacuateJSON(canBringBack: place.canBringBack(among: host?.placeCloudSessions() ?? []).count)
        }, onChange: { [weak self] in
            // task-owner: one hop per change of what `evacuate` read; makes it again and re-arms, ends with the driver.
            Task { @MainActor [weak self] in self?.refreshEvacuate() }
        })
        if place.evacuateShown != data { place.evacuateShown = data }
    }

    struct BulkItem: Encodable { var session: String, at: String, started: Bool, turnRunning: Bool, moving: Bool }
    struct BulkRequest: Encodable { var chats: [BulkItem], selected: [String]?, direction: String }
    struct BulkPlan: Decodable { var moves: [String], parallel: Int }

    private func bulk(toCloud: Bool, sessions named: [String]?) -> CloudPlaceRefusal? {
        // One run at a time: a second would replace the first's progress and Cancel would stop only its own moves.
        if place.evacuationRunning { return .bulkRunning }
        let all = host?.placeChats() ?? []
        let request = BulkRequest(chats: all.map { BulkItem(session: $0.session, at: $0.onCloud ? "cloud" : "local", started: true, turnRunning: $0.turnRunning, moving: $0.moving) },
                                  selected: named, direction: toCloud ? "toCloud" : "toLocal")
        guard let plan = planBulk(request) else { return nil }
        let queue = plan.moves.compactMap { session in all.first { $0.session == session } }
        guard !queue.isEmpty else { return nil }
        // The run is bound to the Cloud account and team the person started it under: each new machine is made under the
        // identity active when its move starts, so a switch mid-run stops it rather than move chats into another account.
        let identity = host?.placeIdentity()
        place.beginEvacuation(direction: request.direction, chats: queue.map { ($0.session, $0.title) })
        // Up to `plan.parallel` moves at once, each worker taking the next chat as its move ends. Plain tasks sharing
        // one queue, not a task group: the compiler cannot check `group.addTask { @MainActor in }` here.
        let pending = PendingMoves(queue)
        for _ in 0..<max(1, plan.parallel) {
            // task-owner: one-shot; ends when no chat is left or the evacuation is stopped.
            Task { @MainActor in
                while !self.place.evacuationStopped, let chat = pending.next() {
                    guard self.sameIdentity(identity) else {
                        // This chat and the others not started stay where they are, shown failed with why (their rows are still
                        // queued); running moves cancel as Cancel does.
                        self.stopForIdentityChange()
                        break
                    }
                    self.place.evacuationPhase(chat.session, .running)
                    if case .success(let ended) = self.start(chat, toCloud: toCloud, trigger: .evacuate) { await ended() }
                    self.place.evacuationPhase(chat.session, .ended)
                }
            }
        }
        return nil
    }

    /// Whether the Cloud identity active now is the one a run started under.
    private func sameIdentity(_ identity: CloudPlaceIdentity?) -> Bool { host?.placeIdentity() == identity }

    /// The account or team changed under a bulk run: no queued chat starts, each says why, and each running move is
    /// cancelled as Cancel cancels it (the reducer says whether it stops).
    private func stopForIdentityChange() {
        guard let host else { return }
        for session in place.stopEvacuation(reason: host.placeIdentityChangedReason()) { place.cancel(session) }
    }

    /// The chats a bulk move has not started yet, shared by its workers.
    @MainActor
    private final class PendingMoves {
        private var chats: IndexingIterator<[CloudPlaceChat]>
        init(_ chats: [CloudPlaceChat]) { self.chats = chats.makeIterator() }
        func next() -> CloudPlaceChat? { chats.next() }
    }

    // MARK: Running a move

    /// Starts the move and lets it run; returns why it did not start.
    @discardableResult
    private func move(_ chat: CloudPlaceChat, toCloud: Bool, trigger: CloudPlaceFlows.Trigger, claims: CloudPlaceClaims = .init()) -> CloudPlaceRefusal? {
        switch start(chat, toCloud: toCloud, trigger: trigger, claims: claims) {
        case .failure(let refusal): return refusal
        case .success(let ended):
            // task-owner: one move; the app's registry tracks its work.
            Task { await ended() }
            return nil
        }
    }

    /// Starts the move; to Cloud, the chat's own VM (Rust's rule): the one it used before when still there and holding no
    /// other chat, else a new one. A move the app refuses at once fails in the chat's flow, so the chat shows why and offers Retry.
    private func start(_ chat: CloudPlaceChat, toCloud: Bool, trigger: CloudPlaceFlows.Trigger,
                       claims: CloudPlaceClaims = .init()) -> Result<@MainActor () async -> Void, CloudPlaceRefusal> {
        guard let host else { return .success({}) }
        let session = chat.session
        // One move per chat, whoever asked: a second never copies the chat again beside the first, nor resets its flow.
        guard !busy(chat) else { return .failure(.moving) }
        running.insert(session)
        switch host.placeRun(chat, toCloud: toCloud, machine: toCloud ? ownMachine(for: session) : nil, trigger: trigger, claims: claims) {
        case .refused(let reason):
            running.remove(session)
            place.refused(session, toCloud: toCloud, trigger: trigger, reason: reason)
            return .failure(.refused(reason))
        case .started(let ended):
            return .success({ @MainActor in
                await ended()
                self.running.remove(session)
            })
        }
    }

    /// Whether the chat's move runs now: one this driver started, or one the app's flow or Bring Back shows moving.
    private func busy(_ chat: CloudPlaceChat) -> Bool { running.contains(chat.session) || chat.moving || place.isMoving(chat.session) }

    func ownMachine(for session: String) -> CloudPlaceMachine? {
        struct Request: Encodable { var session: String, before: String?, machines: [CloudPlaceOwnMachine] }
        struct Reply: Decodable {
            var action: String, machine: String?
            enum CodingKeys: String, CodingKey { case action = "do", machine }
        }
        guard let facts = host?.placeOwnFacts(session),
              let reply = CloudMoveCore().call("place_own_machine", Request(session: session, before: facts.before, machines: facts.machines), as: Reply.self) else { return nil }
        return reply.action == "reuse" ? reply.machine.map(CloudPlaceMachine.reuse) : .create
    }

    // MARK: Auto

    /// Starts watching: every change of a signal asks Rust about each Auto chat. Sleep and wake come in through ``slept(_:)``.
    public func start() {
        guard signals == nil else { return }
        let signals = CloudAutoSignals { [weak self] event in
            guard let self else { return }
            // A turn that ended may be what Auto waited for (a chat idle now): read again at once, as for every other signal.
            if case .turnEnded(let session) = event { turnEnded[session] = place.nowMs }
            evaluate()
        }
        self.signals = signals
        signals.start()
        host?.placeOnTurnEnded { session in signals.post(.turnEnded(session)) }
        // Chats kept on Auto across a relaunch are read now, not at the first signal that happens to change.
        evaluate()
    }

    /// The system is about to sleep (true) or woke (false): told by the app's sleep/wake adapter.
    public func slept(_ asleep: Bool) { signals?.post(.asleep(asleep)) }

    /// Reads the daemon's verdict, then asks Rust what to do with each Auto chat and runs the moves it names.
    public func evaluate() {
        guard signals != nil, let host else { return }
        // AutoCloud is gated behind labs.autoCloud until launch: with it off, no Auto pass runs and no Auto move starts.
        guard place.autoAllowed() else { tick.cancel(); return }
        // A chat kept on Auto whose tab is not listed yet (a relaunch, before its daemon answers) is read at the next tick.
        guard host.placeChats().contains(where: { place.mode(of: $0.session) == "auto" }) || place.modeCells.entries.contains(where: { $0.value == "auto" }) else { tick.cancel(); return }
        tick.schedule(after: .seconds(Self.interval)) { @MainActor [weak self] in self?.evaluate() }
        guard !evaluating else { again = true; return }
        evaluating = true
        // task-owner: one Auto pass; it awaits the daemon's verdict (bounded by the daemon client's timeout), decides, ends.
        Task { @MainActor [weak self] in
            let verdict = await host.placeVerdict()
            guard let self else { return }
            decide(verdict: verdict)
            evaluating = false
            if again { again = false; evaluate() }
        }
    }

    /// One pass on `verdict`: the chats are read again, as they are after the wait.
    func decide(verdict: Data?) {
        guard let signals, let host else { return }
        let autos = host.placeChats().filter { place.mode(of: $0.session) == "auto" }
        let own = signals.own()
        let nowMs = place.nowMs
        for chat in autos {
            // A move that failed or was cancelled waits for the person (Retry), never an Auto loop.
            if let state = place.state(of: chat.session), state == "failed" || state == "cancelled" { continue }
            let turnMs = chat.turnRunning ? chat.turnStartedAtMs.map { UInt64(max(0, Date().timeIntervalSince1970 * 1000 - $0)) } ?? 0 : 0
            let ended = turnEnded[chat.session]
            let ask = CloudAutoSignals.Chat(at: chat.onCloud ? "cloud" : "local", movedByAuto: place.autoMoved.contains(chat.session),
                                            turnRunning: chat.turnRunning, turnMs: turnMs, queued: chat.queued,
                                            idleMs: chat.turnRunning ? 0 : ended.map { nowMs &- $0 } ?? own.idleMs ?? 0,
                                            moving: chat.moving || place.isMoving(chat.session))
            guard let answer = signals.decide(ask, session: chat.session, nowMs: nowMs, own: own, verdict: verdict) else { continue }
            if let line = answer.shadowLine { host.placeShadow(line) }
            switch answer.action {
            case "toCloud": move(chat, toCloud: true, trigger: .auto(answer.reason ?? "away"))
            case "back": move(chat, toCloud: false, trigger: .auto("back"))
            default: break
            }
        }
    }
}
