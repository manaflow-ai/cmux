import CmuxNextActions
import CmuxNextCloud
import CmuxNextDaemon
import Foundation
import os

extension CloudMachineStageInput {
    var stage: CloudMachineStage { stage(machineFailed: CloudStrings.machineFailed) } // the words are the App's
}

extension CloudMachineStage {
    /// The power actions a change on its way holds (``CloudMachine/Status/blocks(_:)``).
    static let powerActions: [(ActionID, CloudMachine.PowerAction)] = [
        ("cloudPauseMachine", .pause), ("cloudResumeMachine", .resume), ("cloudKillMachine", .kill),
    ]

    /// While a pause, resume or delete is on its way, the actions it holds are disabled in the
    /// menu with why, and every run (palette, CLI, MCP, keyboard) is refused with it. A reason
    /// another binder set first (the machine's own state) still applies after this one.
    @MainActor static func gatePowerActions(into registry: ActionRegistry, context: AppActionContext) {
        for (id, action) in powerActions {
            let earlier = registry.action(for: id)?.targetUnavailableReason
            context.setTargetReason(id) { invocation in
                let status = (try? CloudHandlers.machine(invocation, context))?.effectiveStatus
                return status.flatMap { $0.blocks(action) ? CloudStrings.machineChanging($0) : nil } ?? earlier?(invocation)
            }
        }
    }
}

/// A session holds its machine record for ``CloudMachineChanges``.
extension CloudMachineSession: CloudMachineHolder {}

// app-type-allow: the machine confirm is App state beside the session registry (CmuxNextCloud holds no sessions); it cannot
// join CloudService or CloudHandlers, both past their type budget, and a new App file is refused, so it lives beside the stage.
/// Whether a machine the app does not hold or list exists, asked of the machine's own record before anything refuses it.
/// The app's machines are whatever its last list showed: just after a relaunch that list may not have loaded, and a list
/// can leave out a machine that runs (2026-11-29: the app relaunched at 06:09:31Z, refused a send to a running machine as
/// "No Cloud machine has the id" at 06:09:38Z, and the machine was still running at 06:26Z). Every path that would refuse a
/// named machine (a list omission, a send, a start, a move, a bring back, an action handler) asks here first.
@MainActor final class CloudMachineConfirm {
    private weak var cloud: CloudService?
    init(_ cloud: CloudService) { self.cloud = cloud }

    /// Omitted machines whose record is being read before they go (``omitted(_:)``).
    private(set) var omissionChecks: [String: Task<Void, Never>] = [:]
    /// Reads one machine's record; nil reads it with ``CloudService/machineRecord(_:)`` (a test answers here).
    var recordReader: (@MainActor (String) async throws -> CloudMachine)?
    /// The id ``CloudHandlers/machine(_:_:)`` last missed: a bound Cloud run clears it before its body and takes it
    /// right after the body throws (``bind(_:_:_:reason:gone:_:)``), so it never outlives a run.
    var machineMiss: String?

    /// `failure` for a run that named `id` and found no machine: not refused yet, the bind confirms `id` by its own
    /// record first and runs again (``run(_:_:_:gone:body:_:)``).
    func missed(_ id: String, _ failure: ActionFailure) -> ActionFailure {
        machineMiss = id
        return failure
    }

    /// Ends every omission check: the account's machines were dropped.
    func reset() {
        for check in omissionChecks.values { check.cancel() }
        omissionChecks = [:]
    }

    /// The ids a list leaves listed: its rows not destroyed, plus a machine it left out that the app still holds
    /// (`held`), so the sidebar and every send or start agree while that machine's record decides (``omitted(_:)``).
    /// A row the list marks destroyed is never listed, held or not.
    static func listed(_ list: [CloudMachine], previous: Set<String>, held: (String) -> Bool) -> Set<String> {
        let destroyed = Set(list.filter { $0.status == .destroyed }.map(\.id))
        return Set(list.filter { $0.status != .destroyed }.map(\.id)).union(previous.filter { held($0) && !destroyed.contains($0) })
    }

    /// A list left out `machineID`. That is not proof it is gone: a list read during a relaunch or a backend blip can
    /// leave out a running machine (06:09Z, 2026-11-29: the app forgot a running machine and refused a send to it). Its
    /// own record decides: not_found or destroyed removes it; a running, starting or sleeping record keeps it; any other
    /// record (failed, deleting, a retired provider row) goes, as the omission said; an unread record keeps it until the
    /// next list asks again. An omission while its check runs adds nothing. No read-order bump: one above a check in
    /// flight would make that check's not_found land as stale and keep a gone machine.
    func omitted(_ machineID: String) {
        guard let cloud, omissionChecks[machineID] == nil, cloud.machines.session(machineID) != nil else { return }
        // task-owner: one record read per omitted machine, cancelled with the account (reset, from dropAllMachines).
        // main-hop-allow: one network record read per omitted machine (not per frame); its only main work is
        // the one model apply ``record(_:)`` makes, the same as a refresh's reconcile.
        omissionChecks[machineID] = Task { @MainActor [weak self] in
            guard let self else { return }
            let check = await record(machineID)
            guard !Task.isCancelled else { return }
            omissionChecks[machineID] = nil
            if check == .live, let service = self.cloud, let status = service.machines.session(machineID)?.machine.status, !Self.keptWhenOmitted(status) {
                service.removeConfirmedMachine(machineID, destructionConfirmed: false)
            }
            if case .unread(let reason) = check {
                self.cloud?.logger.error("omitted machine kept, its record unread: \(reason, privacy: .public)")
            }
        }
    }

    /// The record states an omitted machine is kept in: running, paused, or on its way to one.
    nonisolated static func keptWhenOmitted(_ status: CloudMachine.Status) -> Bool {
        [.running, .paused, .pausing, .starting, .provisioning].contains(status)
    }

    /// The session for `machineID`, confirmed by its own record when the app does not hold or list it (``lookup(_:listed:)``):
    /// nil only when the platform says the machine is gone, `unread`'s error when its record could not be read, so a
    /// refusal says why and keeps its Retry instead of calling the machine deleted. `listed`: the session must also be on
    /// this account's list (``CloudService/listedMachineIDs``), as a send's and a start's are.
    func session(_ machineID: String, listed: Bool = false, unread: (String) -> any Error) async throws -> CloudMachineSession? {
        switch await lookup(machineID, listed: listed) {
        case .held(let session): return session
        case .gone: return nil
        case .unread(let reason): throw unread(reason)
        }
    }

    /// What ``lookup(_:listed:)`` found: the session, or why there is none (the platform says the machine is gone, or its
    /// record could not be read), so a refusal never calls an unread machine deleted.
    enum Lookup {
        case held(CloudMachineSession)
        /// `status`: what the record said (not_found or destroyed); nil when a live record is not on this account's list.
        case gone(status: String?)
        case unread(String)
    }

    /// Waits for the first list, then reads the machine's record (``record(_:)``) when the app still does not hold it.
    func lookup(_ machineID: String, listed: Bool = false) async -> Lookup {
        guard let cloud else { return .unread(CloudStrings.signInFirst) }
        let held = { [weak cloud] () -> CloudMachineSession? in
            guard let cloud, let session = cloud.machines.session(machineID), !listed || cloud.listedMachineIDs.contains(machineID) else { return nil }
            return session
        }
        if let session = held() { return .held(session) }
        await CloudWait.firstList(loaded: { [weak cloud] in cloud?.hasLoadedCurrentMachines ?? true },
                                  signedIn: { [weak cloud] in cloud?.isSignedIn ?? false }, read: { [weak cloud] in _ = await cloud?.refresh() })
        if let session = held() { return .held(session) }
        switch await record(machineID) {
        case .live: return held().map(Lookup.held) ?? .gone(status: nil)
        case .gone(let status): return .gone(status: status)
        case .unread(let reason): return .unread(reason)
        }
    }

    /// What one machine's own record said (``record(_:)``).
    enum RecordCheck: Equatable {
        /// The machine is live and the app has its session.
        case live
        /// The platform answered not_found or destroyed (`status`): the app holds no session for it.
        case gone(status: String)
        /// The record could not be read; `reason` says why.
        case unread(String)
    }

    /// Reads `machineID`'s record where it was made (`cloud.machine.get`) and applies it as a newer read than any list
    /// asked before: a live record adds or updates its session, and only not_found or destroyed removes it.
    func record(_ machineID: String) async -> RecordCheck {
        guard let cloud, !cloud.policyDisabled else { return .unread(self.cloud?.unavailableReason ?? CloudStrings.noMachine) }
        let account = cloud.account
        let connectsAtRead = cloud.machines.session(machineID)?.connects ?? 0
        let read = cloud.beginRecordRead(machineID: machineID)
        defer { cloud.finishRecordRead(read) }
        var record: CloudMachine?
        do {
            record = try await (recordReader ?? { [weak cloud] id in
                guard let cloud else { throw CancellationError() }
                return try await cloud.machineRecord(id)
            })(machineID)
        } catch let failure as CloudAppOpFailure where failure.code == "cmux.cloud.not_found" {
            record = nil // not this account's machine either way
        } catch {
            return .unread(CloudStrings.errorText(error))
        }
        // A read that outlived its account (a sign-out, a team switch) changes nothing.
        guard !Task.isCancelled, !cloud.policyDisabled, account == cloud.account else { return .unread(CloudStrings.signInFirst) }
        guard let record, record.status != .destroyed else {
            // A newer read that saw the machine (a list asked after this read) keeps it.
            if read > cloud.recordReadApplied[machineID, default: 0] {
                cloud.recordReadApplied[machineID] = read
                cloud.removeConfirmedMachine(machineID, destructionConfirmed: true)
            }
            return cloud.machines.session(machineID) == nil ? .gone(status: record == nil ? "not_found" : "destroyed") : .live
        }
        if let session = cloud.machines.session(machineID) {
            cloud.apply(record, to: session, read: read, connectsAtRead: connectsAtRead)
            cloud.listedMachineIDs.insert(machineID)
        } else if read > cloud.recordReadApplied[machineID, default: 0] {
            cloud.listedMachineIDs.insert(machineID)
            cloud.recordReadApplied[machineID] = read
            cloud.addSession(cloud.changes.applyingPending(to: cloud.setup.machineEnvironment(record, account: account, defaults: cloud.move.ledger), read: read))
        }
        return cloud.machines.session(machineID) == nil ? .unread(cloud.unavailableReason ?? CloudStrings.noMachine) : .live
    }

    /// ``ActionRegistry/bind(_:unavailable:invoke:)`` for a Cloud action: a run naming a machine the app does not hold yet
    /// is confirmed by the machine's own record before it is refused, then runs again (``run(_:_:_:gone:body:_:)``).
    /// `gone`: the refusal when the record says no Cloud machine has the id (default unknownMachine).
    static func bind(_ id: ActionID, _ registry: ActionRegistry, _ context: AppActionContext, reason: @escaping @MainActor () -> String?,
                     gone: (@MainActor (String) -> String)? = nil, _ body: @escaping @MainActor (ActionInvocation) throws -> Void) {
        // action-wait-allow: a run naming a machine the app holds is the plain bind's; only a miss waits, on the network
        // (the first list, then the machine's record): nothing local can say whether that machine exists.
        registry.bind(id, unavailable: reason, invoke: { [weak registry, weak cloud = context.services.cloud] invocation in
            cloud?.confirm.machineMiss = nil
            do { try body(invocation) } catch {
                let missed = cloud?.confirm.machineMiss
                cloud?.confirm.machineMiss = nil
                guard let registry else { return }
                // The miss is this run's own (cleared before the body): a machine target, or a `machine` argument a handler checked.
                guard let missed, (error as? ActionFailure)?.isNotFound == true else { return registry.refuse(thrown: error) }
                registry.settle(run(missed, registry, context, gone: gone, body: body, invocation), of: id, invocation)
            }
        })
    }

    /// Before refusing `id` this waits for the first list, then reads the machine's own record (``record(_:)``): only a
    /// platform not_found or a destroyed record answers unknownMachine, and a machine it finds runs `body` again (a
    /// refusal of that second run is the run's).
    static func run(_ id: String, _ registry: ActionRegistry, _ context: AppActionContext, gone: (@MainActor (String) -> String)? = nil,
                    body: @escaping @MainActor (ActionInvocation) throws -> Void, _ invocation: ActionInvocation) -> ActionEffect {
        let unknown = ActionWorkFailure(refusal: .notFound, reason: gone?(id) ?? CloudStrings.unknownMachine(id))
        let services = context.services, cloud = services.cloud
        let holds = { services.machines.session(id) != nil || services.machines.cloud.contains { $0.daemon.identity?.machineResourceID?.rawValue == id } }
        return registry.trackedWorkEffect(cancellationFailure: unknown, authorize: {
            await CloudWait.firstList(loaded: { [weak cloud] in cloud?.hasLoadedCurrentMachines ?? true },
                                      signedIn: { cloud.isSignedIn }, read: { _ = await cloud.refresh() })
            if holds() { return nil }
            switch await cloud.confirm.record(id) {
            case .live: return holds() ? nil : unknown
            // A custom `gone` refusal (deliver secrets' "names required") is about the argument, not a machine the Cloud API called gone.
            case .gone(let status): return gone == nil ? confirmedGone(unknown, status: status) : unknown
            case .unread(let reason): return ActionWorkFailure(refusal: .unavailable, reason: reason)
            }
        }, start: { [weak registry] in
            cloud.confirm.machineMiss = nil
            do { try body(invocation) } catch { registry?.refuse(thrown: error) }
            return nil
        })
    }

    /// The refusal for a machine its own Cloud record says is gone: `not_found` as before, with `confirmed_by` `cloud_api`
    /// and `record_status` in its data, so a caller (the CLI's `cloud exec`) can tell it from a list miss. Nil `status`: `unknown`.
    nonisolated static func confirmedGone(_ unknown: ActionWorkFailure, status: String?) -> ActionWorkFailure {
        guard let status else { return unknown }
        var failure = ActionWorkFailure(code: "not_found", reason: unknown.message, details: ["confirmed_by": "cloud_api", "record_status": status])
        failure.refusal = .notFound
        return failure
    }

    /// ``run(_:_:_:gone:body:_:)`` for an effect handler: `effect` runs on a session the app holds; one it does not hold is
    /// confirmed by its own record first (``lookup(_:listed:)``), so an effect never refuses a running machine the last
    /// list left out.
    static func bindEffect(_ id: ActionID, _ registry: ActionRegistry, _ context: AppActionContext, reason: @escaping @MainActor () -> String?,
                           _ effect: @escaping @MainActor (ActionInvocation, CloudMachineSession) -> ActionEffect) {
        registry.bindEffect(id, unavailable: reason) { [weak registry] invocation in
            let confirm = context.services.cloud.confirm
            confirm.machineMiss = nil
            do { return effect(invocation, try CloudHandlers.machine(invocation, context)) } catch {
                let missed = confirm.machineMiss
                confirm.machineMiss = nil
                guard let registry, let missed, (error as? ActionFailure)?.isNotFound == true else { return .refused(RefusalStrings.describe(error)) }
                let unknown = ActionWorkFailure(refusal: .notFound, reason: CloudStrings.unknownMachine(missed))
                let found = ConfirmedMachine()
                // action-wait-allow: only a miss waits, on the network (the first list, then the machine's record).
                return registry.trackedWorkEffect(cancellationFailure: unknown, authorize: {
                    switch await confirm.lookup(missed) {
                    case .held(let session): found.session = session; return nil
                    case .gone(let status): return confirmedGone(unknown, status: status)
                    case .unread(let reason): return ActionWorkFailure(refusal: .unavailable, reason: reason) // never "no such machine"
                    }
                }, start: { [weak registry] in
                    guard let session = found.session, let registry else { return unknown }
                    registry.settle(effect(invocation, session), of: id, invocation)
                    return nil
                })
            }
        }
    }
}

/// The session a confirming effect's record read found (``CloudMachineConfirm/bindEffect(_:_:_:reason:_:)``), handed
/// from its wait to its start.
@MainActor private final class ConfirmedMachine {
    var session: CloudMachineSession?
}
