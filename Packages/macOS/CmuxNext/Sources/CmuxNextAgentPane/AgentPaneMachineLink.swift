public import CmuxNextDaemon
import CmuxNextCompat
import CmuxNextSettings
public import Foundation // State.retryAt is a public Date (#74112)

/// The agent pane's side of the machine-state feed (Leo, 2026-10-28: "you just get a little green
/// dot ... as if you were working on your own computer, but now it's remote"). A chat on another
/// machine gets that machine's link for the composer strip's dot (`machineLink`), the sidebar
/// header's same word (the App's ``state``), so the strip and the sidebar never disagree; and
/// using a machine whose link is down reconnects it (``reconnecting(machine:)``). The App owns one
/// (`AgentTabStore`) and hands it to each pane's model. Not an AgentPaneView extension: that type
/// is at its size limit.
public final class AgentPaneMachineLink {
    /// One pane's machine link: `link` is `connected`, `connecting`, `offline`, `paused` or
    /// `attention` (the sidebar's `MachineLinkState`); `words` says it ("Reconnecting…").
    public nonisolated struct State: Equatable, Sendable {
        public var machine: String
        public var link: String
        public var words: String
        /// The machine's status under the link word (`SidebarMachine.Status`, `failed`, `disconnected`,
        /// `resuming`, …): the page tells a link on its way from one that ended (cmux#74023).
        public var status: String?
        /// Why the link ended, in the app's words (a Cloud machine's stage failure); nil while it is up or on its way.
        public var detail: String?
        /// When the app next connects an ended link on its own (``EndedLinkRetry``); nil when none is due.
        public var retryAt: Date?
        /// The person disconnected this machine (an SSH host whose Disconnect stands): only the person connects it
        /// again, and the page says `detail` (which names it and its Connect) at once.
        public var personDisconnected: Bool

        public init(machine: String, link: String, words: String, status: String? = nil, detail: String? = nil, retryAt: Date? = nil,
                    personDisconnected: Bool = false) {
            self.machine = machine
            self.link = link
            self.words = words
            self.status = status
            self.detail = detail
            self.retryAt = retryAt
            self.personDisconnected = personDisconnected
        }

        var json: CmuxNextSettings.JSONValue {
            var object: [String: CmuxNextSettings.JSONValue] = ["machine": .string(machine), "link": .string(link), "words": .string(words)]
            if let status { object["status"] = .string(status) }
            if let detail { object["detail"] = .string(detail) }
            // Epoch ms, as the page reads it (machineLink.ts `retryAt`).
            if let retryAt { object["retryAt"] = .number((retryAt.timeIntervalSince1970 * 1000).rounded()) }
            if personDisconnected { object["personDisconnected"] = .bool(true) }
            return .object(object)
        }

        /// The app ended this link and connects it again only when asked (a click, a use, ``EndedLinkRetry``).
        var ended: Bool { link == "offline" && status.map(EndedLinkRetry.endedStatuses.contains) == true }
    }

    /// What a chat that needs a machine finds its link doing.
    public nonisolated enum Use: Sendable {
        /// Its handshake finished: a failure was not the link's.
        case up
        /// Connecting or reconnecting on its own: wait for it.
        case coming
        /// Dropped or never came up: reconnect it, then wait.
        case down
        /// A person must act first (sign-in, an update), or the machine is unknown.
        case stuck
    }

    /// The link of the machine `view`'s chat runs on, read through Observation (the App reads its
    /// machine registry); nil for a chat on this Mac.
    public var state: @MainActor (AgentPaneView) -> State? = { _ in nil } {
        didSet { restart() }
    }
    /// What machine `id`'s link is doing now, read through Observation.
    public var use: @MainActor @Sendable (String) -> Use = { _ in .stuck }
    /// Runs the machine header's own Reconnect on machine `id`.
    public var reconnect: @MainActor (String) -> Void = { _ in }
    /// Connects machine `id`'s ended link again without waking a paused machine (a Cloud machine's
    /// ``EndedLinkRetry``); the App wires it, and a machine it does not retry ignores it.
    public var retryEnded: @MainActor (String) -> Void = { _ in }
    /// How long a chat waits for its machine to come back before its call fails as it did.
    public var budget: Duration = .seconds(45)
    /// The ended links' retries (``EndedLinkRetry``): each one due, and how many ran since the link was last up.
    private var retries = EndedLinkRetry.Schedule()
    /// Each remote chat's link states and live paints, as app events for `cmux events`.
    public let events = RemoteChatEvents()

    /// The pages pushed so far, held weakly, for the pushes on a change.
    private let views = NSHashTable<AgentPaneView>.weakObjects()
    private var observation: Task<Void, Never>?
    /// How many chats wait on each machine's link now: only the first runs its Reconnect.
    private var waiting: [String: Int] = [:]

    public init() {}

    /// The link, read now, as a page host event; `view` then also gets every change.
    func event(for view: AgentPaneView) -> AgentPageEvent {
        if !views.contains(view) {
            views.add(view)
            // The new page's machine joins what the observation reads.
            restart()
        }
        return Self.event(state(view))
    }

    /// `view`'s page no longer gets the link (its tab released it); the last page gone ends the
    /// observation.
    public func forget(_ view: AgentPaneView) {
        guard views.contains(view) else { return }
        views.remove(view)
        restart()
    }

    static func event(_ state: State?) -> AgentPageEvent {
        AgentPageEvent(kind: "machineLink", value: state?.json ?? .null)
    }

    private func send(_ state: State?, to view: AgentPaneView) {
        let event = Self.event(state)
        view.deliver([event], scripts: [])
    }

    private func restart() {
        observation?.cancel()
        observation = nil
        guard views.count > 0 else {
            // No chat shows a machine any more: no ended link is retried for it.
            for timer in retries.timers.values { timer.cancel() }
            retries = EndedLinkRetry.Schedule(attempts: retries.attempts)
            return
        }
        // task-owner: the App's tab store (app lifetime); event-driven (Observation on the
        // machines' link state). Cancelled when it is restarted (a page joins or is forgotten,
        // `state` is set) and not restarted once no page is left (``forget(_:)``);
        // also ends at the next change once this instance or its pages are gone (held weakly).
        observation = Task { [weak self] in
            var last: [ObjectIdentifier: State?] = [:]
            let reads = ObservationStream { [weak self] () -> [(AgentPaneView, State?)] in
                guard let self else { return [] }
                return views.allObjects.map { ($0, state($0)) }
            }
            for await read in reads {
                guard let self, !read.isEmpty else { return }
                // A shown chat's ended link connects again on its own, on a backoff (cmux#74023).
                reconcileRetries(read.compactMap { $0.1 })
                let schedule = retries
                let pages = read.map { page in (page.0, page.1.map { schedule.stamped($0) }) }
                for (view, state) in pages where last[ObjectIdentifier(view)] != .some(state) {
                    // Pushed again after a restart too: the value is the whole state, so a repeat changes nothing.
                    last[ObjectIdentifier(view)] = .some(state)
                    send(state, to: view)
                }
            }
        }
    }

    // MARK: - Retry an ended link

    /// Schedules a retry for each shown machine whose link ended, cancels the ones whose link is
    /// back or no longer shown, and forgets the backoff of a link that came up.
    private func reconcileRetries(_ states: [State]) {
        let plan = retries.reconcile(states, now: Date())
        for machine in plan.cancelled { retries.timers.removeValue(forKey: machine)?.cancel() }
        for (machine, delay) in plan.scheduled {
            // task-owner: one retry timer per ended machine link; cancelled when the link comes back,
            // its last page goes or the observation restarts with another plan.
            retries.timers[machine] = Task { [weak self] in
                // wakeup-allow: a backoff timer for an ended link a shown chat needs (EndedLinkRetry)
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let self else { return }
                retries.fired(machine)
                retryEnded(machine)
                restart() // pushes the state without its retry time
            }
        }
    }

    // MARK: - Reconnect on use

    /// The attach client's ``AgentSessionAttachClient/Reconnect`` for a chat on machine `machine`:
    /// a connection that fails (its endpoint, its socket or its handshake) reconnects the machine
    /// when its link is down and tries once more, so the send the person made goes out once the
    /// handshake finished, with no Reconnect or Retry click.
    public nonisolated func reconnecting(machine: String) -> AgentSessionAttachClient.Reconnect {
        let wait: @MainActor @Sendable (String) async -> Bool = { [weak self] machine in await self?.awaitLink(machine) ?? false }
        return { await wait(machine) }
    }

    /// Reconnects `machine` when its link is down (``reconnect``) and waits up to ``budget`` for
    /// its handshake; true once it finished. A machine on its way is only waited for. Stops on the
    /// handshake, a link that needs a person (`stuck`: a refused sign-in, a required update), the
    /// deadline or the caller's cancellation (structured: a cancelled send stops waiting at once
    /// and is not retried). Chats waiting on one machine run one Reconnect.
    func awaitLink(_ machine: String) async -> Bool {
        guard !Task.isCancelled else { return false }
        let first = waiting[machine] == nil
        // At most one Reconnect per wait: now when the link is down, else once if a link that was
        // on its way turns out down (a Cloud link that ended reads as on its way while the app
        // reads the machine list to learn whether a pause ended it).
        let reconnected = ReconnectOnce(done: !first)
        switch use(machine) {
        case .up, .stuck: return false
        case .coming: break
        case .down: if first { reconnected.done = true; reconnect(machine) }
        }
        waiting[machine, default: 0] += 1
        defer {
            let left = (waiting[machine] ?? 1) - 1
            waiting[machine] = left > 0 ? left : nil
        }
        let (use, reconnect) = (use, reconnect)
        let back = await Self.settles(within: budget) { () -> Bool? in
            switch use(machine) {
            case .up: return true
            case .stuck: return false
            case .coming: return nil
            case .down:
                if !reconnected.done { reconnected.done = true; reconnect(machine) }
                return nil
            }
        }
        return back && !Task.isCancelled
    }

    /// Whether one wait already ran its Reconnect (main actor only).
    @MainActor private final class ReconnectOnce: Sendable {
        var done: Bool
        init(done: Bool) { self.done = done }
    }

    /// The first answer `settled` gives (nil: not yet) within `limit`, else false: an observation,
    /// bounded by a one-shot deadline.
    private static func settles(within limit: Duration, _ settled: @escaping @MainActor @Sendable () -> Bool?) async -> Bool {
        if let answer = settled() { return answer }
        // concurrency-allow: the observation task exits on cancellation; this bounds a machine link's return
        return await withTaskGroup(of: Bool.self) { group -> Bool in
            group.addTask {
                for await answer in ObservationStream({ settled() }) { if let answer { return answer } }
                return false
            }
            group.addTask {
                // wakeup-allow: one-shot deadline for a machine link to come back
                try? await Task.sleep(for: limit)
                return false
            }
            defer { group.cancelAll() }
            return await group.next() ?? false
        }
    }
}

/// The backoff by which the app connects an ended machine link again while a chat shows it (cmux#74023:
/// a Cloud chat said "Reconnecting to cloud-chats-11…" for hours while its link had ended and nothing
/// redialed). A link the app ended (`failed`, `disconnected`) waits 5 s, then twice as long each time,
/// at most a minute, with ±20 % jitter so chats on many machines do not dial at once. A link that
/// comes up starts the backoff over. Nothing asks the person to retry (scripts/cmux-next/check-retry-prompts.py).
public nonisolated struct EndedLinkRetry {
    public nonisolated init() {}
    /// The statuses of a link the app ended and connects again only when asked.
    public static let endedStatuses: Set<String> = ["failed", "disconnected"]
    static let firstMs = 5_000
    static let capMs = 60_000

    /// The wait before retry number `attempt` (0 first), `jitter` in 0...1 spreading it ±20 %.
    public static func delay(attempt: Int, jitter: Double) -> Duration {
        .milliseconds(delayMs(attempt: attempt, jitter: jitter))
    }

    static func delayMs(attempt: Int, jitter: Double) -> Int {
        let base = min(firstMs << min(max(attempt, 0), 10), capMs)
        let permille = 800 + Int((400 * min(max(jitter, 0), 1)).rounded())
        return base * permille / 1_000
    }

    /// What ``Schedule/reconcile(_:now:jitter:)`` changes: the timers to cancel and the waits to start.
    struct Plan {
        var cancelled: [String] = []
        var scheduled: [(String, Duration)] = []
    }

    /// Each machine's next retry and its count since the link was last up (main actor only).
    struct Schedule {
        var due: [String: Date] = [:]
        var attempts: [String: Int] = [:]
        var timers: [String: Task<Void, Never>] = [:]

        /// The retries the shown `states` call for at `now`: a new one for each ended link with none
        /// due, none for a link back or gone; a link that is up forgets its count.
        mutating func reconcile(_ states: [AgentPaneMachineLink.State], now: Date, jitter: () -> Double = { Double.random(in: 0...1) }) -> Plan {
            var plan = Plan()
            var ended = Set<String>()
            for state in states {
                if state.ended { ended.insert(state.machine) }
                if state.status == "connected" { attempts[state.machine] = nil }
            }
            for machine in due.keys.sorted() where !ended.contains(machine) {
                due[machine] = nil
                plan.cancelled.append(machine)
            }
            for machine in ended.sorted() where due[machine] == nil {
                let ms = EndedLinkRetry.delayMs(attempt: attempts[machine] ?? 0, jitter: jitter())
                due[machine] = now.addingTimeInterval(TimeInterval(ms) / 1_000)
                plan.scheduled.append((machine, .milliseconds(ms)))
            }
            return plan
        }

        /// Machine `machine`'s retry ran: the next one waits longer.
        mutating func fired(_ machine: String) {
            due[machine] = nil
            timers[machine] = nil
            attempts[machine, default: 0] += 1
        }

        /// `state` with its next retry's time, when one is due.
        func stamped(_ state: AgentPaneMachineLink.State) -> AgentPaneMachineLink.State {
            var state = state
            if state.ended { state.retryAt = due[state.machine] }
            return state
        }
    }
}
