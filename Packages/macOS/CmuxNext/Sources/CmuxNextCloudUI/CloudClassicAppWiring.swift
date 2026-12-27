public import CmuxNextCloud
public import CmuxNextCompat
public import CmuxNextDaemonService
import CmuxNextWakeups
public import Foundation
public import Observation
import os

/// The paid Classic account's machines: the sidebar's sections and the Cloud v1 pane read this one list. It follows the
/// account's plan reads, independently of any open composer.
@MainActor @Observable
public final class CloudClassicAppWiring {
    /// Where the last list read stands; a failed one keeps the machines it had.
    public enum Load: Sendable { case idle, loading, loaded, failed(any Error) }

    public private(set) var sessions = KeyedList<ClassicCloudMachineSession>()
    /// Whether the signed-in account has a paid Classic plan: it decides every Classic surface, machines or not.
    public private(set) var isClassicEntitled = false
    public private(set) var load = Load.idle
    /// The plan's sizes, ceilings and use, as Classic lists them.
    public private(set) var limits: ClassicCloudLimits?
    /// What the machines' agents used; nil while there is no reading.
    private(set) var usage: ClassicCloudUsage?
    /// `usage` as the rows say it.
    var usageLines: [String: String] { usageWording.words(of: usage) { $0?.lines ?? [:] } }
    @ObservationIgnored private let usageWording = ClassicCloudWording<ClassicCloudUsage?, [String: String]>()
    /// Machines on their way, and those that failed, until retried or dismissed.
    var creates: [ClassicCloudCreate] = []
    /// The person's pins and order of the machines.
    private(set) var order = ClassicCloudMachineOrder()
    /// The machine opened last, New Cloud Workspace's first choice.
    @ObservationIgnored public var lastOpened: String?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var usageTask: Task<Void, Never>?
    @ObservationIgnored private var planTask: Task<Void, Never>?
    @ObservationIgnored private let planRetry = DemandTimer(owner: "classic-cloud.plan")
    /// `GET /api/billing/plan` as the signed-in person; nil while signed out.
    @ObservationIgnored public var planReply: @MainActor () async throws -> Data? = { nil }
    /// Re-reads the person's teams, at most once in ten seconds: a launch whose first read failed names no team.
    @ObservationIgnored var readTeams: @MainActor () -> Void = {}
    @ObservationIgnored private var auth: CloudAuth?
    @ObservationIgnored private var client: CloudClassicVMs?
    @ObservationIgnored private var makeSession: ((CloudClassicVMs.VM) -> ClassicCloudMachineSession)?
    @ObservationIgnored private var removed: ((DaemonService) -> Void)?
    /// The account and team the list was read for.
    @ObservationIgnored private(set) var account: String?
    @ObservationIgnored private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "cloud")

    public init() {}

    public func configure(auth: CloudAuth, binary: URL?, pathsRoot: URL, deviceName: String,
                          deviceFingerprint: @escaping @Sendable () async throws -> String,
                          makeDaemon: @escaping (String) -> DaemonService, removed: @escaping (DaemonService) -> Void) {
        guard let binary else { return }
        self.auth = auth
        self.removed = removed
        readTeams = { [weak auth] in auth?.activeTeam.refreshIfOld(age: .seconds(10)) }
        let vms = CloudClassicVMs(auth: auth, configuration: auth.configuration)
        client = vms
        makeSession = { vm in
            ClassicCloudMachineSession(vm: vm, vms: vms, binary: binary, pathsRoot: pathsRoot, daemon: makeDaemon(vm.id),
                                       deviceFingerprint: deviceFingerprint, deviceName: deviceName)
        }
    }

    /// Reads the account's plan: a paid Classic plan lists its machines, any other has none. A failed read changes
    /// nothing and is asked again a few times.
    public func readPlan() { readPlan(retries: [.seconds(3), .seconds(15), .seconds(60)]) }

    private func readPlan(retries: ArraySlice<Duration>) {
        planTask?.cancel()
        planRetry.cancel()
        guard let auth, let scope = auth.accountKey else { return clear() }
        // task-owner: this inventory; a newer read, account change or sign-out cancels it.
        planTask = Task { [weak self] in
            do {
                guard let reply = try await self?.planReply() else { return }
                let plan = try await ClassicPlan.read(reply)
                guard let self, !Task.isCancelled, auth.accountKey == scope else { return }
                apply(plan, account: scope)
            } catch {
                guard let self, !Task.isCancelled, auth.accountKey == scope else { return }
                logger.error("classic plan read failed: \(String(describing: error), privacy: .public)")
                guard let wait = retries.first else { return }
                planRetry.schedule(after: wait) { @MainActor [weak self] in self?.readPlan(retries: retries.dropFirst()) }
            }
        }
    }

    func apply(_ plan: ClassicPlan, account scope: String) {
        logger.info("classic plan: \(plan.subscriptionPlanId ?? "none", privacy: .public) team=\(plan.teamPlanId ?? "none", privacy: .public)")
        guard plan.includesCloud else { return clear() }
        if scope != account { clear(); account = scope; order = .read(account: scope) }
        isClassicEntitled = true
        reload()
    }

    /// Reads the machine list and the teams again. A failure stays visible in the pane, with Retry.
    @discardableResult
    public func reload() -> Task<Void, Never>? {
        guard isClassicEntitled else { return nil }
        readTeams()
        guard let auth, let client, let scope = account else { return nil }
        refreshTask?.cancel()
        load = .loading
        // task-owner: this inventory; a newer read, account change or sign-out cancels it.
        let task = Task { [weak self] in
            do {
                let listing = try await client.list()
                guard let self, !Task.isCancelled, auth.accountKey == scope else { return }
                // Classic stays usable after a NEXT migration: every VM it lists is shown.
                replace(with: listing.machines)
                limits = listing.limits
                load = .loaded
                readUsage(client, account: scope)
            } catch {
                guard let self, !Task.isCancelled, account == scope else { return }
                logger.error("classic machine list failed: \(String(describing: error), privacy: .public)")
                load = .failed(error)
            }
        }
        refreshTask = task
        return task
    }

    /// The rows do not wait for it: a server that has no reading leaves them saying so.
    private func readUsage(_ client: CloudClassicVMs, account scope: String) {
        usageTask?.cancel()
        // task-owner: this inventory; a newer read, account change or sign-out cancels it.
        usageTask = Task { [weak self] in
            let reading = try? await client.usage()
            guard let self, !Task.isCancelled, account == scope, usage != reading else { return }
            usage = reading
        }
    }

    /// Who may be invited into the active team, for the Invite dialog; nil: no team, or its plan cannot be read.
    func teamSeats() async -> ClassicCloudInvite.Seats? {
        guard let id = auth?.activeTeam.id, let detail = try? await auth?.teamDetail(id: id) else { return nil }
        let limit = detail.billing?.memberLimit
        return .init(canInvite: detail.viewer.permissions.inviteMembers, limit: limit, open: limit.map { max(0, $0 - (detail.billing?.memberCount ?? 0)) })
    }

    var activeTeam: (id: String, name: String)? { auth?.activeTeam.team.map { ($0.id, $0.displayName) } }

    /// The Classic calls for the account the list was read for; nil once it is gone.
    var vms: CloudClassicVMs? { isClassicEntitled ? client : nil }

    /// A machine just made joins the list at once, before Classic lists it.
    func adopt(_ vm: CloudClassicVMs.VM) -> ClassicCloudMachineSession? {
        if let session = sessions[key: vm.id] { session.update(vm); return session }
        guard isClassicEntitled, let session = makeSession?(vm) else { return nil }
        sessions.append(session, key: vm.id)
        return session
    }

    public func clear() {
        planTask?.cancel()
        planTask = nil
        planRetry.cancel()
        for task in [refreshTask, usageTask] { task?.cancel() }
        (refreshTask, usageTask) = (nil, nil)
        account = nil
        lastOpened = nil
        load = .idle
        (limits, usage) = (nil, nil)
        creates = []
        order = .init()
        if isClassicEntitled { isClassicEntitled = false }
        replace(with: [])
    }

    /// Pins, unpins or moves a machine; the sidebar's sections follow the same order.
    func reorder(_ edit: (inout ClassicCloudMachineOrder, _ shown: [String]) -> Void) {
        guard let account else { return }
        edit(&order, sessions.map(\.machineID))
        order.save(account: account)
        arrange(sessions.map { $0 })
    }

    private func arrange(_ listed: [ClassicCloudMachineSession]) {
        let byID = Dictionary(listed.map { ($0.machineID, $0) }, uniquingKeysWith: { first, _ in first })
        var next = KeyedList<ClassicCloudMachineSession>()
        for id in order.sorted(listed.map(\.machineID)) { if let session = byID[id] { next.append(session, key: id) } }
        sessions = next
    }

    private func replace(with listed: [CloudClassicVMs.VM]) {
        var next = KeyedList<ClassicCloudMachineSession>()
        for vm in listed where !next.contains(key: vm.id) {
            guard let session = sessions[key: vm.id] ?? makeSession?(vm) else { continue }
            session.update(vm)
            next.append(session, key: vm.id)
        }
        let expired = sessions.filter { !next.contains(key: $0.machineID) }
        arrange(next.map { $0 })
        for session in expired {
            session.close()
            removed?(session.daemon)
        }
    }
}
