package import CmuxNextCloud
package import CmuxNextDaemon
package import CmuxNextPages
import CmuxNextCompat
import CmuxNextWakeups
import Foundation
import Observation

/// Selects and prepares the owner's Cloud machine for the Settings sign-in.
@MainActor
package struct SettingsCloudClaudeLogin {
    private let host: SettingsCloudClaudeLoginHost
    private let candidates: SettingsCloudClaudeCandidates

    package init(host: SettingsCloudClaudeLoginHost) {
        self.host = host
        candidates = SettingsCloudClaudeCandidates(ids: host.machineIDs, candidate: { host.machine($0)?.candidate })
    }

    package struct Candidate {
        let record: CloudMachine
        let status: CloudMachine.Status
        let linked: Bool
        let supportsLogin: Bool

        package init(record: CloudMachine, status: CloudMachine.Status, linked: Bool, supportsLogin: Bool) {
            self.record = record
            self.status = status
            self.linked = linked
            self.supportsLogin = supportsLogin
        }
    }

    package enum MachineChoice: Equatable {
        case ready(String)
        case link(String)
        case create
        case unavailable
    }

    package static func pickMachine(_ candidates: [Candidate], owner: String?, personal: Bool,
                            preferred: String? = nil, requirePreferred: Bool = false, environment: String? = nil, name: String? = nil) -> MachineChoice {
        let owned = candidates.filter { candidate in
            let record = candidate.record
            guard environment == nil || record.environmentId == environment else { return false }
            guard name == nil || record.title == name else { return false }
            if personal { return CloudTransferRules.isOwner(record, user: owner) }
            // A record with no creator id may be the person's own: the link's owner answer decides after it connects.
            return CloudCallerOwnership(creator: record.createdBy, caller: owner) != .team
        }.sorted { $0.record.id < $1.record.id }
        if let name, !requirePreferred, candidates.contains(where: { $0.record.title == name }), owned.count != 1 {
            return .unavailable
        }
        let candidates = requirePreferred ? owned.filter { $0.record.id == preferred } : owned
        let linked = candidates.filter { $0.status == .running && $0.linked && $0.supportsLogin }
        if let ready = linked.first(where: { $0.record.id == preferred }) ?? linked.first {
            return .ready(ready.record.id)
        }
        // Paused, offline, or linked on an older daemon: connecting resumes it and waits out its update.
        if let offline = candidates.first(where: {
            [.paused, .running, .starting, .provisioning, .unknown].contains($0.status)
        }) {
            return .link(offline.record.id)
        }
        // Only teammates' machines (or none): the person gets their own.
        return requirePreferred || (name != nil && !candidates.isEmpty) ? .unavailable : .create
    }

    package func install(on models: SettingsModels, setup: CloudSetup) {
        models.cloudClaudeLogin = { state(preferred: $0, environment: $1, name: $2) }
        models.prepareCloudClaudeLogin = { try await prepare(preferred: $0, environment: $1, name: $2) }
        models.refreshCloudClaudeMachines = host.refreshMachines
        models.observeCloudClaudeAccount { host.account() }
        models.onCloudSignIn = { agent, machine, environment in
            setup.machineSignInCompleted(agent: agent, machine: machine, environment: environment)
        }
    }

    private func state(preferred: String?, environment: String?, name: String?) -> SettingsModels.CloudClaudeLogin {
        guard let account = host.account(), host.hasLoadedMachines(),
              case .ready(let id) = choice(preferred: preferred, requirePreferred: preferred != nil, environment: environment, name: name), let session = host.machine(id) else {
            return .connectable
        }
        return .ready(machine(session, account: account))
    }

    private func prepare(preferred: String?, environment: String?, name: String?) async throws -> SettingsModels.CloudClaudeMachine? {
        guard let account = host.account() else { throw CancellationError() }
        let check: @MainActor () throws -> Void = {
            try Task.checkCancellation()
            guard host.account() == account else { throw CancellationError() }
        }
        let choose = { choice(preferred: preferred, requirePreferred: preferred != nil, environment: environment, name: name, fresh: true) }
        do {
            try check()
            if name != nil || !host.hasLoadedMachines() || [.create, .unavailable].contains(choose()) {
                guard await host.refreshMachines() else { throw Self.startFailure }
                try check()
            }
            guard host.hasLoadedMachines() else { throw Self.startFailure }

            let session: SettingsCloudClaudeMachineLink
            switch choose() {
            case .ready(let id), .link(let id):
                guard let existing = host.machine(id) else { throw Self.startFailure }
                session = existing
            case .unavailable:
                throw Self.startFailure
            case .create:
                guard let created = try await host.createMachine(environment, name, check) else { return nil }
                session = created
            }

            guard name == nil || session.candidate.record.title == name else { throw Self.startFailure }
            try await session.connect(check)
            let owner = await session.ownerLink()
            try check()
            guard session.linkHeld() else { throw Self.startFailure }
            guard owner != nil else {
                throw PageError(code: "cmux.models.shared_machine", message: "Cloud machine is shared")
            }
            guard session.supportsLogin() else {
                throw PageError(code: "cmux.models.unsupported", message: "Cloud machine does not support Settings sign-in")
            }
            return machine(session, account: account)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try check()
            throw (error as? PageError) ?? Self.startFailure
        }
    }

    package static var startFailure: PageError {
        PageError(code: "cmux.models.machine_start_failed", message: "Cloud machine start failed")
    }

    /// The pick over the kept candidates (``SettingsCloudClaudeCandidates``). A Settings pass reads them as kept, so it
    /// observes one revision and no machine; `fresh` (the sign-in's own prepare, outside a pass) rebuilds what changed first.
    private func choice(preferred: String? = nil, requirePreferred: Bool = false, environment: String? = nil, name: String? = nil,
                        fresh: Bool = false) -> MachineChoice {
        let owner = host.caller(), personal = host.personal()
        let key = [owner, personal ? "personal" : "team", preferred, requirePreferred ? "required" : nil, environment, name]
        return candidates.pick(key, fresh: fresh) {
            Self.pickMachine($0, owner: owner, personal: personal, preferred: preferred, requirePreferred: requirePreferred,
                             environment: environment, name: name)
        }
    }

    private func machine(_ session: SettingsCloudClaudeMachineLink, account: [String?]) -> SettingsModels.CloudClaudeMachine {
        let id = session.candidate.record.id
        let scope: @MainActor @Sendable () -> Bool = {
            host.account() == account && host.machineIDs().contains(id)
        }
        let liveOwner = session.ownerLink
        let endpoint = session.endpoint
        let owner: AgentSessionAttachClient.OwnerLink = {
            guard !Task.isCancelled, let link = await liveOwner(), await scope() else { return nil }
            return link
        }
        return .init(id: id, name: session.candidate.record.title, environment: session.candidate.record.environmentId, request: { op, fields in
            try Task.checkCancellation()
            guard scope() else { throw CancellationError() }
            let link = await owner()
            try Task.checkCancellation()
            guard scope() else { throw CancellationError() }
            guard link != nil else { return Data(#"{"refused":{"reason":"shared_machine"}}"#.utf8) }
            let client = AgentSessionAttachClient(surface: 0, endpoint: endpoint)
            let reply: Data
            do {
                reply = try await client.settingsClaudeLogin(op, fields, ownerLink: owner)
            } catch {
                await client.close()
                throw error
            }
            await client.close()
            guard scope() else { throw CancellationError() }
            return reply
        }, openCallback: { url, owner, current in
            guard !Task.isCancelled, scope(), current() else { return false }
            return await session.openCallback(url, owner, { scope() && current() })
        })
    }
}

/// The Settings sign-in pick's candidates, one per listed Cloud machine, kept between passes. A machine's entry is
/// rebuilt only when what it read changes (its record, status or daemon link), and the list only when the listed
/// machines change. The pick used to build every listed machine's link on every Settings pass and register all their
/// properties with the pass's observation (`SettingsCloudClaudeLogin.choice`, 10.7 ms/s of the NIGHTLY's main thread
/// at 176 machines on 2026-11-29; Leo's sidebar lists 649). A pass now reads ``revision`` and, while it is unchanged,
/// the last pick for the same inputs.
@Observable @MainActor
final class SettingsCloudClaudeCandidates {
    typealias Candidate = SettingsCloudClaudeLogin.Candidate
    typealias Choice = SettingsCloudClaudeLogin.MachineChoice

    /// Moves when a kept entry or the list changed; a Settings pass observes it instead of every machine.
    private(set) var revision = 0
    /// Entries built since the start (tests: an unchanged pass builds none, a change builds one).
    @ObservationIgnored private(set) var builds = 0
    @ObservationIgnored private var kept: [String: Candidate] = [:]
    @ObservationIgnored private var listed: Set<String> = []
    @ObservationIgnored private var stale: Set<String> = []
    @ObservationIgnored private var listStale = true
    @ObservationIgnored private var scheduled = false
    @ObservationIgnored private var memo: (revision: Int, key: [String?], choice: Choice)?
    @ObservationIgnored private let listTracking = SingleArmedTracking()
    @ObservationIgnored private var entryTracking: [String: SingleArmedTracking] = [:]
    @ObservationIgnored private let ids: @MainActor () -> Set<String>
    @ObservationIgnored private let candidate: @MainActor (String) -> Candidate?

    init(ids: @escaping @MainActor () -> Set<String>, candidate: @escaping @MainActor (String) -> Candidate?) {
        self.ids = ids
        self.candidate = candidate
    }

    /// The pick for `key` over the kept candidates, computed once per revision and key. Outside `fresh`, what changed
    /// is rebuilt in the next main-actor turn (then ``revision`` moves and the pass runs again), so a pass never
    /// registers the machines' own properties with its observation.
    func pick(_ key: [String?], fresh: Bool, _ compute: ([Candidate]) -> Choice) -> Choice {
        if fresh { refresh() } else { scheduleIfStale() }
        let now = revision
        if let memo, memo.revision == now, memo.key == key { return memo.choice }
        let choice = compute(Array(kept.values))
        memo = (now, key, choice)
        return choice
    }

    /// Rebuilds the list and the entries that changed, each under its own observation, and moves ``revision`` when any did.
    func refresh() {
        scheduled = false
        var changed = false
        if listStale {
            listStale = false
            let now = listTracking.track(shape: []) { ids() } onChange: { [weak self] in MainDelivery().later { self?.listChanged() } }
            for id in listed.subtracting(now) { kept[id] = nil; entryTracking[id] = nil; stale.remove(id); changed = true }
            stale.formUnion(now.subtracting(listed))
            listed = now
        }
        for id in stale where listed.contains(id) {
            builds += 1
            let tracking = entryTracking[id] ?? SingleArmedTracking()
            entryTracking[id] = tracking
            kept[id] = tracking.track(shape: []) { candidate(id) } onChange: { [weak self] in MainDelivery().later { self?.entryChanged(id) } }
            changed = true
        }
        stale = []
        if changed { revision += 1 }
    }

    private func listChanged() { listStale = true; scheduleIfStale() }
    private func entryChanged(_ id: String) { stale.insert(id); scheduleIfStale() }

    private func scheduleIfStale() {
        guard !scheduled, listStale || !stale.isEmpty else { return }
        scheduled = true
        // One main-queue turn per batch of changes: it rebuilds what changed and ends.
        MainDelivery().later { [weak self] in self?.refresh() }
    }
}
