public import CmuxNextHomeEngine
public import Foundation

/// Who drives a Chief's computer, in this app (Chief computer take-over, DESIGN "Control lease").
///
/// One owner per computer kind. For a user Cloud machine attached to a Chief on this Mac, this store
/// IS the lease: `cloud computer-control` (``effect(_:knows:)``, bound by the App's `CloudHandlers`), the
/// profile's Computer tab and the Chief's `cloud_computer` tool all read and change it here, per
/// machine id, in memory (a relaunch starts every machine at `chief`), and a hold ends by itself
/// ``leaseIdleMs`` after the person's last take-over or input, computed when it is read, as the Worker
/// computes `LEASE_IDLE_MS` (no timer). For a Cloud Chief's own sandbox
/// the Worker owns the lease; this store keeps the last answer of its routes
/// (``ChiefComputerControlClient``) so every view of that Chief reads one value.
///
/// Observers are held weakly by their token: dropping the token stops the calls.
@MainActor
public final class ChiefComputerControlStore {
    /// The Cloud machine each Chief of this Mac uses as its computer, by conversation (its card's pick).
    public var attachedMachines: [String: String] = [:]

    /// One computer: a Cloud machine by id, or a Cloud Chief's sandbox by its agent id.
    public enum Key: Hashable, Sendable {
        case machine(String)
        case agent(String)
    }

    /// What `cloud computer-control` asks.
    public enum Action: String, Sendable, CaseIterable {
        case status
        case takeOver = "take_over"
        case handBack = "hand_back"
        case requestHuman = "request_human"
    }

    /// A run the store refuses, with the words the caller hears.
    public enum Refusal: String, Error, Equatable {
        /// No machine, an id no Cloud machine has, or (for an ask) one this app does not list.
        case noMachine
        /// An action other than the four.
        case badAction
        /// A change from another client (a phone, another Mac): only this Mac changes the lease.
        case notHere
        /// Only the person's own gesture does this: a take-over, or giving back a computer the person
        /// took over (a Chief's `hand_back` ends only its own `request_human`). The message starts
        /// with the code `computer.user_origin_required`, which the Chief's tool reads.
        case userOriginRequired
        /// An automated run (the Chief, an agent, the CLI, MCP) on a machine whose computer the person
        /// holds: exec, file writes and chats there wait until they give it back. The message starts
        /// with the code `computer.human_has_control`, as the Worker's refusal for a Cloud Chief's sandbox.
        case humanHasControl

        public var message: String {
            switch self {
            case .noMachine: String(localized: "cloud.computerControl.noMachine", defaultValue: "Name the Cloud machine whose computer it is (machine).", table: "HostedChief", bundle: .localizedModule)
            case .badAction: String(localized: "cloud.computerControl.badAction", defaultValue: "Unknown action. Try status.", table: "HostedChief", bundle: .localizedModule)
            case .notHere: String(localized: "cloud.computerControl.notHere", defaultValue: "Who drives a Chief's computer changes only on this Mac.", table: "HostedChief", bundle: .localizedModule)
            case .userOriginRequired: "computer.user_origin_required: " + String(localized: "cloud.computerControl.userOriginRequired", defaultValue: "Only the person can take over this computer or give it back once they took it.", table: "HostedChief", bundle: .localizedModule)
            case .humanHasControl: "computer.human_has_control: " + String(localized: "cloud.computerControl.humanHasControl", defaultValue: "The person is using this machine's computer. Wait until they give it back.", table: "HostedChief", bundle: .localizedModule)
            }
        }
    }

    /// The banner of the Chief's ask on machine `title`: its title, and the reason or the next step.
    public static func askText(machine title: String, reason: String?) -> (title: String, body: String) {
        (String(format: String(localized: "cloud.computerControl.askTitle", defaultValue: "Your Chief needs you on %@", table: "HostedChief", bundle: .localizedModule), title),
         reason ?? String(localized: "cloud.computerControl.askBody", defaultValue: "Take over its computer to continue.", table: "HostedChief", bundle: .localizedModule))
    }

    /// One lease as Rust's `chief_settings.computerLease*` reads and answers it.
    nonisolated struct Lease: Codable, Equatable {
        var state: Wire
        /// The person holds it because the Chief asked (``Action/requestHuman``), and has not taken
        /// it over themselves since.
        var askedByChief = false
        /// The person's last take-over or input, in ms since 1970; 0 while they did neither.
        var lastHumanMs: Int64 = 0

        @MainActor init(state: HomeChiefComputerControlState) { self.state = Wire(state) }
    }

    /// A person's hold on a machine with no take-over or input for this long returns to the Chief,
    /// a Chief's ask nobody answered too (the Worker's `LEASE_IDLE_MS` for a sandbox).
    public nonisolated static let leaseIdleMs: Int64 = 10 * 60_000

    private final class Observer {
        let onChange: @MainActor () -> Void
        init(_ onChange: @escaping @MainActor () -> Void) { self.onChange = onChange }
    }

    private struct WeakObserver {
        weak var observer: Observer?
    }

    /// A machine reads as in use this long after an automated run's last action (a Chief thinks between steps, and the person gets time to click into it).
    public nonisolated static let useWindowMs: Int64 = 60_000

    private var leases: [Key: Lease] = [:]
    /// Each machine's last automated action, in ms since 1970.
    private var automatedUseMs: [String: Int64] = [:]
    private var observers: [Key: [WeakObserver]] = [:]
    /// Whether the account may have a Chief computer, per agent, as the sandbox route last said.
    private var entitlement: [String: Bool] = [:]
    /// The status read in flight per agent (``refresh(agent:client:)``): one at a time.
    private var refreshing: [String: Task<Void, Never>] = [:]
    /// Now, in ms since 1970 (tests pass their own).
    public var now: () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded()) }
    /// The Chief asked the person to take over machine `id` (posts the attention notice).
    public var onHumanRequested: ((_ machine: String, _ state: HomeChiefComputerControlState) -> Void)?
    /// The Chief's ask on machine `id` ended: the person took over or the computer went back to the
    /// Chief (withdraws that notice).
    public var onAskEnded: ((_ machine: String) -> Void)?

    public init() {}

    /// The machine id as the store keys it (the Cloud id as the machine list has it, trimmed), or nil
    /// for one no machine has (empty, too long, or with characters no Cloud machine id uses).
    /// Rust's `chief_settings.computerMachineKey`.
    public nonisolated static func machineKey(_ raw: String) -> String? {
        let reply: MachineReply? = try? ChiefHomeRules.rule("chief_settings.computerMachineKey", RawRequest(raw: raw))
        return reply?.machine
    }

    /// A reason as the lease keeps it: trimmed, at most 200 characters, nil when empty.
    /// Rust's `chief_settings.computerTrimmedReason`.
    public nonisolated static func trimmedReason(_ raw: String?) -> String? {
        let reply: ReasonReply? = try? ChiefHomeRules.rule("chief_settings.computerTrimmedReason", RawRequest(raw: raw))
        return reply?.reason
    }

    // MARK: Reads

    /// The lease of `key`; nil while a sandbox's is not known yet. A machine nobody changed reads `chief`.
    public func state(_ key: Key) -> HomeChiefComputerControlState? {
        if let lease = current(key) { return lease.state.value }
        if case .machine = key { return .chief }
        return nil
    }

    /// The lease of `key` now. The read that finds a machine's hold past its end gives it back: from
    /// that end, as the Worker dates it, and an ask's notice goes away (``onAskEnded``).
    /// Rust's `chief_settings.computerLeaseCurrent` decides.
    private func current(_ key: Key) -> Lease? {
        guard let lease = leases[key], case .machine = key else { return leases[key] }
        let reply: CurrentReply? = try? ChiefHomeRules.rule("chief_settings.computerLeaseCurrent",
                                                       LeaseRequest(lease: lease, machine: true, nowMs: now()))
        guard let reply, let next = reply.lease else { return lease }
        leases[key] = next
        runEffects(reply.effects, key, next)
        return next
    }

    /// Runs Rust's effects for `key`, whose lease is `lease` now, in order.
    private func runEffects(_ effects: [Effect], _ key: Key, _ lease: Lease) {
        for effect in effects {
            switch effect {
            case .askEnded: if case .machine(let machine) = key { onAskEnded?(machine) }
            case .humanRequested: if case .machine(let machine) = key { onHumanRequested?(machine, lease.state.value) }
            case .notify: notify(key)
            }
        }
    }

    /// Whether the account may have a computer for Chief `agent`; nil until the route said.
    public func entitled(agent: String) -> Bool? { entitlement[agent] }

    /// Calls `onChange` whenever `key`'s lease changes, while the returned token lives.
    public func observe(_ key: Key, _ onChange: @escaping @MainActor () -> Void) -> AnyObject {
        let observer = Observer(onChange)
        observers[key, default: []].removeAll { $0.observer == nil }
        observers[key, default: []].append(WeakObserver(observer: observer))
        return observer
    }

    // MARK: Machine leases (this store owns them)

    /// Refuses an automated run (`byPerson` false: the Chief, an agent, the CLI, MCP, a script, another
    /// client) that would act on machine `raw` (exec, a file write, a chat) while the person holds its
    /// computer, as the Worker refuses a Cloud Chief's exec on its own sandbox then. The person's own
    /// gesture, and any run on a machine the Chief holds, pass.
    public func checkNotHeld(machine raw: String, byPerson: Bool) throws(Refusal) {
        guard !byPerson, let machine = Self.machineKey(raw) else { return }
        let reply: RefusalReply? = try? ChiefHomeRules.rule("chief_settings.computerLeaseNotHeld",
                                                       HeldRequest(byPerson: byPerson, state: state(.machine(machine)).map(Wire.init)))
        if let refusal = reply?.refusal.flatMap(Refusal.init(rawValue:)) { throw refusal }
    }

    /// An automated run just acted on machine `raw` (the Chief's `cloud_computer` runs through exec).
    /// The first after a quiet spell tells the observers, so the chat's preview comes up at once.
    public func noteAutomatedUse(machine raw: String) {
        guard let machine = Self.machineKey(raw) else { return }
        let quiet = !isInUse(machine: machine)
        automatedUseMs[machine] = now()
        if quiet { notify(.machine(machine)) }
    }

    /// Whether an automated run acted on machine `raw` within ``useWindowMs``.
    public func isInUse(machine raw: String) -> Bool {
        guard let machine = Self.machineKey(raw), let last = automatedUseMs[machine] else { return false }
        let reply: InUseReply? = try? ChiefHomeRules.rule("chief_settings.computerLeaseInUse", InUseRequest(lastAutomatedMs: last, nowMs: now()))
        return reply?.inUse ?? false
    }

    /// The person's input on machine `raw`'s desktop while they hold it: it stays theirs for
    /// ``leaseIdleMs`` more. The viewer's address carries the id in lower case, so the case is not
    /// compared. Runs per input event: only held machines compare.
    public func noteInput(machine raw: String) {
        let ids = leases.compactMap { key, lease -> String? in
            guard case .machine(let machine) = key, lease.state.value.holder == .human else { return nil }
            return machine
        }
        guard !ids.isEmpty else { return }
        let reply: MachineReply? = try? ChiefHomeRules.rule("chief_settings.computerLeaseInput", InputRequest(raw: raw, held: ids))
        guard let machine = reply?.machine else { return }
        let held = Key.machine(machine)
        guard current(held)?.state.value.holder == .human else { return }
        leases[held]?.lastHumanMs = now()
    }

    /// One `cloud computer-control` run from its raw arguments: the machine's key and its lease after.
    /// `fromAnotherClient`: a phone or another Mac asked (only `status` answers it, default deny).
    /// `knows`: whether this app lists the machine; an ask about one it does not posts nothing.
    public func run(machine raw: String?, action rawAction: String?, reason: String?, fromAnotherClient: Bool,
                    byPerson: Bool, knows: (String) -> Bool) throws(Refusal) -> (machine: String, state: HomeChiefComputerControlState) {
        let known = raw.flatMap(Self.machineKey).map(knows) ?? false
        let reply: RunReply? = try? ChiefHomeRules.rule("chief_settings.computerLeaseRun",
                                                   RunRequest(machine: raw, action: rawAction, fromAnotherClient: fromAnotherClient, knows: known))
        if let refusal = reply?.refusal.flatMap(Refusal.init(rawValue:)) { throw refusal }
        guard let machine = reply?.machine else { throw .noMachine }
        guard let action = reply?.action.flatMap(Action.init(rawValue:)) else { throw .badAction }
        return (machine, try perform(action, machine: machine, reason: reason, byPerson: byPerson))
    }

    /// Runs `action` on machine `machine` (a ``machineKey(_:)``) and answers its lease after.
    /// `byPerson`: the person's own gesture in this app (the profile's buttons, the palette).
    @discardableResult
    public func perform(_ action: Action, machine: String, reason: String? = nil, byPerson: Bool) throws(Refusal) -> HomeChiefComputerControlState {
        let key = Key.machine(machine)
        let request = PerformRequest(lease: leases[key], action: action.rawValue, reason: reason, byPerson: byPerson, nowMs: now())
        guard let reply: PerformReply = try? ChiefHomeRules.rule("chief_settings.computerLeasePerform", request) else {
            return state(key) ?? .chief
        }
        if let lease = reply.lease {
            leases[key] = lease
            runEffects(reply.effects, key, lease)
        }
        if let refusal = reply.refusal.flatMap(Refusal.init(rawValue:)) { throw refusal }
        return reply.state?.value ?? reply.lease?.state.value ?? .chief
    }

    // MARK: Sandbox leases (the Worker owns them)

    /// The Worker's answer for Chief `agent`'s sandbox: its lease and, from the status route, whether
    /// the account may have a computer.
    public func apply(agent: String, state: HomeChiefComputerControlState?, entitled: Bool?) {
        if let entitled { entitlement[agent] = entitled }
        guard let state else { return }
        let key = Key.agent(agent)
        // The Worker's since_ms only grows: an older answer (a status read that left before a
        // take-over's reply came back) never overwrites a newer lease. 0 is a lease the Worker reset
        // (a new sandbox), which always lands.
        let reply: LandsReply? = try? ChiefHomeRules.rule("chief_settings.computerLeaseApply",
                                                     ApplyRequest(known: leases[key]?.state, state: Wire(state)))
        guard reply?.lands ?? true else { return }
        leases[key] = Lease(state: state)
        notify(key)
    }

    /// Reads Chief `agent`'s sandbox lease through the status route; a read already in flight answers
    /// for this one too. A failed read keeps the last lease.
    public func refresh(agent: String, client: ChiefComputerControlClient) {
        guard refreshing[agent] == nil else { return }
        // task-owner: one status read per agent, in `refreshing` until it answers
        refreshing[agent] = Task { [weak self] in
            let snapshot = try? await client.status(agent: agent)
            guard let self else { return }
            self.refreshing[agent] = nil
            if let snapshot { self.apply(agent: agent, state: snapshot.control, entitled: snapshot.entitled) }
        }
    }

    /// The status read in flight for `agent` (tests wait on it).
    public func refreshTask(agent: String) -> Task<Void, Never>? { refreshing[agent] }

    /// The status route's reply `body` for Chief `agent`, read by another caller (the profile's
    /// Computer tab reads it on its own cadence): its lease lands here with no request of its own.
    public func ingest(agent: String, statusBody body: Data) {
        guard let snapshot = ChiefComputerControlClient.statusSnapshot(body) else { return }
        apply(agent: agent, state: snapshot.control, entitled: snapshot.entitled)
    }

    private func notify(_ key: Key) {
        let live = (observers[key] ?? []).compactMap(\.observer)
        observers[key] = live.map { WeakObserver(observer: $0) }
        for observer in live { observer.onChange() }
    }
}

// MARK: Rust's `chief_settings.computer*` wire

extension ChiefComputerControlStore {
    /// `HomeChiefComputerControlState` on the wire.
    nonisolated struct Wire: Codable, Equatable {
        var holder: String
        var sinceMs: Int64
        var reason: String?

        @MainActor init(_ state: HomeChiefComputerControlState) {
            holder = state.holder.rawValue
            sinceMs = state.sinceMs
            reason = state.reason
        }

        @MainActor var value: HomeChiefComputerControlState {
            HomeChiefComputerControlState(holder: HomeChiefComputerHolder(rawValue: holder) ?? .chief, sinceMs: sinceMs, reason: reason)
        }
    }

    /// What the store does after a step, in order.
    nonisolated enum Effect: String, Decodable {
        case askEnded, humanRequested, notify
    }

    nonisolated struct RawRequest: Encodable { var raw: String? }
    nonisolated struct MachineReply: Decodable { var machine: String? }
    nonisolated struct ReasonReply: Decodable { var reason: String? }
    nonisolated struct LeaseRequest: Encodable {
        var lease: Lease?
        var machine: Bool
        var nowMs: Int64
    }
    nonisolated struct CurrentReply: Decodable {
        var lease: Lease?
        var effects: [Effect]
    }
    nonisolated struct PerformRequest: Encodable {
        var lease: Lease?
        var action: String
        var reason: String?
        var byPerson: Bool
        var nowMs: Int64
    }
    nonisolated struct PerformReply: Decodable {
        var lease: Lease?
        var state: Wire?
        var refusal: String?
        var effects: [Effect]
    }
    nonisolated struct RunRequest: Encodable {
        var machine: String?
        var action: String?
        var fromAnotherClient: Bool
        var knows: Bool
    }
    nonisolated struct RunReply: Decodable {
        var machine: String?
        var action: String?
        var refusal: String?
    }
    nonisolated struct HeldRequest: Encodable {
        var byPerson: Bool
        var state: Wire?
    }
    nonisolated struct RefusalReply: Decodable { var refusal: String? }
    nonisolated struct InUseRequest: Encodable {
        var lastAutomatedMs: Int64
        var nowMs: Int64
    }
    nonisolated struct InUseReply: Decodable { var inUse: Bool }
    nonisolated struct InputRequest: Encodable {
        var raw: String
        var held: [String]
    }
    nonisolated struct ApplyRequest: Encodable {
        var known: Wire?
        var state: Wire
    }
    nonisolated struct LandsReply: Decodable { var lands: Bool }
}

