import CmuxNextCloud
import CmuxNextDaemon
import Foundation

@MainActor
extension CloudService {
    private var listAccount: [String?] { [auth.user?.id, auth.teamID] }

    var listFacts: CloudMachineListFacts {
        CloudMachineListFacts(isSignedIn: auth.isSignedIn, isRestoring: auth.isRestoring,
                              hasLoadedMachines: hasLoadedMachines, loadedFor: loadedAccount,
                              account: listAccount)
    }

    var hasLoadedCurrentMachines: Bool { listFacts.hasLoadedCurrentMachines }

    @discardableResult
    func refresh() async -> Bool {
        guard auth.isSignedIn, unavailableReason == nil else { return false }
        let account = listAccount
        let refreshed = await refreshGate.run { [weak self] in
            guard let self else { return false }
            return await self.performRefresh()
        }
        return refreshed && auth.isSignedIn && unavailableReason == nil && account == listAccount && hasLoadedCurrentMachines
    }

    private func performRefresh() async -> Bool {
        guard auth.isSignedIn, unavailableReason == nil, !Task.isCancelled else { return false }
        changes.start()
        lastRefresh = .now
        listGeneration += 1
        let generation = listGeneration
        let read = beginRecordRead()
        defer { finishRecordRead(read) }
        let account = listAccount
        let connectsAtRead = Dictionary(machines.cloud.map { ($0.machineID, $0.connects) }, uniquingKeysWith: { first, _ in first })
        do {
            let list = try await appServerMachines()
            guard listGeneration == generation, auth.isSignedIn, listAccount == account,
                  unavailableReason == nil, !Task.isCancelled else { return false }
            lastError = nil
            lastListFailure = nil
            reconcile(list, read: read, connectsAtRead: connectsAtRead)
            readPlan(account: account)
            changes.listed(machines.cloud.map(\.machine)) { [weak self] in _ = await self?.refresh() }
            hasLoadedMachines = true
            loadedAccount = account
            listedMachineIDs = CloudMachineConfirm.listed(list, previous: listedMachineIDs) { machines.session($0) != nil }
            listLoadedAt = .now
            return true
        } catch {
            guard listGeneration == generation, auth.isSignedIn, listAccount == account,
                  unavailableReason == nil, !Task.isCancelled else { return false }
            lastError = CloudStrings.errorText(error)
            lastListFailure = error as? CloudAppOpFailure
            logger.error("machine list failed: \(CloudAppOpFailure.logText(error), privacy: .public)")
            readPlan(account: account)
            return false
        }
    }

    @discardableResult
    func refresh(ifOlderThan age: Duration) async -> Bool {
        if let last = lastRefresh, last.duration(to: .now) < age { return hasCurrentList(within: age) }
        return await refresh()
    }

    func hasCurrentList(within age: Duration) -> Bool {
        CloudListFreshness.isCurrent(loadedAt: hasLoadedMachines ? listLoadedAt : nil,
                                    loadedFor: loadedAccount, account: listAccount,
                                    now: .now, within: age)
    }

    func beginRecordRead(machineID: String? = nil) -> Int {
        recordReads += 1
        if let machineID { recordReadsOutstanding[recordReads] = machineID }
        changes.readIssued(recordReads)
        return recordReads
    }

    func finishRecordRead(_ read: Int) {
        guard recordReadsOutstanding.removeValue(forKey: read) != nil else { return }
        processDeferredRecordRemovals()
    }

    func reconcile(_ list: [CloudMachine], read: Int, connectsAtRead: [String: Int] = [:]) {
        guard !policyDisabled else { return }
        let visible = list.filter { $0.status != .destroyed }
        for machine in visible {
            if let session = machines.session(machine.id) {
                apply(machine, to: session, read: read, connectsAtRead: connectsAtRead[machine.id])
            } else {
                guard read > recordReadApplied[machine.id, default: 0] else { continue }
                recordReadApplied[machine.id] = read
                let prepared = changes.applyingPending(to: setup.machineEnvironment(machine, account: account, defaults: move.ledger), read: read)
                addSession(prepared)
            }
        }
        let ids = Set(visible.map(\.id))
        for session in machines.cloud where !ids.contains(session.machineID) {
            deferredRecordRemovals[session.machineID] = max(read, deferredRecordRemovals[session.machineID, default: 0])
        }
        processDeferredRecordRemovals()
    }

    private func processDeferredRecordRemovals() {
        guard !policyDisabled else { return }
        for (machineID, read) in deferredRecordRemovals {
            if recordReadApplied[machineID, default: 0] >= read {
                deferredRecordRemovals[machineID] = nil
                continue
            }
            guard !recordReadsOutstanding.contains(where: { $0.key > read && $0.value == machineID }) else { continue }
            deferredRecordRemovals[machineID] = nil
            confirm.omitted(machineID)
        }
    }

    func removeConfirmedMachine(_ machineID: String, destructionConfirmed _: Bool) {
        deferredRecordRemovals[machineID] = nil
        listedMachineIDs.remove(machineID)
        guard machines.session(machineID) != nil else { return }
        changes.removed(machineID)
        machines.remove(machineID)?.disconnect()
    }

    func apply(_ machine: CloudMachine, to session: CloudMachineSession, read: Int, connectsAtRead: Int? = nil) {
        defer { finishRecordRead(read) }
        guard !policyDisabled, machine.id == session.machineID,
              read > recordReadApplied[machine.id, default: 0], machines.session(machine.id) === session else { return }
        recordReadApplied[machine.id] = read
        if machine.status == .destroyed {
            session.machine = machine
            removeConfirmedMachine(machine.id, destructionConfirmed: true)
            return
        }
        let prepared = changes.applyingPending(to: setup.machineEnvironment(machine, account: account, defaults: move.ledger), read: read)
        session.listed(prepared, connectsAtRead: connectsAtRead ?? session.connects)
    }

    @discardableResult
    func addSession(_ machine: CloudMachine) -> CloudMachineSession? {
        guard !policyDisabled else { return nil }
        guard let connector = CloudCarrierDial.Connector(machine: machine.id, service: .mux, cli: binary,
                                                          auth: auth, platform: configuration.relayAPIBaseURL(),
                                                          team: machine.team, stateDirectory: tuiState, streams: nil) else { return nil }
        let serve = CloudCarrierServe(connector: connector, paths: paths)
        let resolver = CloudCarrierResolver(serve: serve) { @MainActor [weak self, id = machine.id] in
            CloudCallerOwnership(creator: self?.machines.session(id)?.machine.createdBy, caller: self?.auth.platformUserID)
        }
        let local = machines.local
        let session = CloudMachineSession(machine: machine,
                                          appLink: CloudLinkSession(key: CloudLinkKey(machine: machine.id), resolver: resolver),
                                          localIdentity: { [weak local] in local?.identity }, mainWork: mainWork)
        session.daemon.workTracker = machines.local.workTracker
        session.daemon.onPaneNotReady = machines.local.onPaneNotReady
        session.daemon.paneNotReadyText = machines.local.paneNotReadyText
        session.resumer = { [weak self] id, origin in
            try await self?.resumeMachine(id, origin: origin == .user ? .user : .script)
        }
        session.refresher = { [weak self] force in
            if force { _ = await self?.refresh() } else { _ = await self?.refresh(ifOlderThan: .seconds(30)) }
        }
        machines.add(session)
        session.connect()
        return session
    }

    func dropAllMachines() {
        listGeneration += 1
        changes.stop()
        for session in machines.cloud { machines.remove(session.machineID)?.disconnect() }
        recordReadApplied = [:]
        recordReadsOutstanding = [:]
        deferredRecordRemovals = [:]
        confirm.reset()
        listedMachineIDs = []
        machines.cloudLimits = nil
        planReadError = nil
        hasLoadedMachines = false
        loadedAccount = nil
        listLoadedAt = nil
        lastRefresh = nil
    }

    func deleteMachine(_ machineID: String) async throws {
        try await changes.run(.deleting, machineID: machineID, of: { machines.session(machineID) },
                              onRollback: { [weak self] id in self?.machines.session(machineID)?.mutationFailed(id) }) {
            _ = try await appServerApprovedCall("cloud.machine.delete", args: .object(["machine": .string(machineID)]), confirm: { true })
        }
        listGeneration += 1
        if let session = machines.session(machineID) { session.retainForDeleteTransition() }
        changes.began { [weak self] in _ = await self?.refresh() }
        logger.info("deleted machine \(machineID, privacy: .public)")
    }

    func pauseMachine(_ machineID: String) async throws {
        try await changes.run(.pausing, machineID: machineID, of: { machines.session(machineID) },
                              onRollback: { [weak self] id in self?.machines.session(machineID)?.mutationFailed(id) }) {
            _ = try await appOps("cloud.machine.pause", .object(["machine": .string(machineID)]), UUID().uuidString, .user)
            machines.session(machineID)?.suspend(pausing: true)
        }
        changes.began(machineID: machineID) { [weak self] in _ = await self?.refresh() }
        if !changes.isPushed(machineID) { _ = await refresh() }
    }

    func resumeMachine(_ machineID: String, origin: AppsRunRequest.Origin = .user) async throws {
        try await changes.run(.starting, machineID: machineID, origin: origin, of: { machines.session(machineID) },
                              onRollback: { [weak self] id in self?.machines.session(machineID)?.mutationFailed(id) }) {
            _ = try await appOps("cloud.machine.start", .object(["machine": .string(machineID)]), UUID().uuidString, .user)
        }
        changes.began(machineID: machineID) { [weak self] in _ = await self?.refresh() }
        if !changes.isPushed(machineID) { _ = await refresh() }
    }

    func setIdlePause(_ machineID: String, minutes: Int) async throws {
        _ = try await appOps("cloud.machine.idle_policy.set", .object([
            "machine": .string(machineID), "idle_seconds": .number(Double(minutes) * 60),
        ]), UUID().uuidString, .user)
        machines.session(machineID)?.machine.idlePauseMinutes = minutes
    }

    func renameMachine(_ machineID: String, to name: String) async throws {
        _ = try await appOps("cloud.machine.rename", .object([
            "machine": .string(machineID), "name": .string(name.isEmpty ? machineID : name),
        ]), UUID().uuidString, .user)
        machines.session(machineID)?.machine.displayName = name.isEmpty ? nil : name
    }

    @discardableResult
    func machineChange(_ op: String, _ args: [String: JSONValue], answers record: String? = nil,
                       key: String? = nil, allow: @MainActor () async -> Bool) async throws -> String? {
        guard await allow() else { throw CloudMachineCreateFlow.Failure.declined }
        return try await appServerApprovedCall(op, args: .object(args), key: key, confirm: { true }).recordID(record, op: op)
    }

    func appServerMachines() async throws -> [CloudMachine] {
        var machines: [CloudMachine] = []
        var cursor: String?
        for _ in 0..<50 {
            var args: [String: JSONValue] = ["limit": .number(100)]
            if let cursor { args["cursor"] = .string(cursor) }
            let page = try await appOps("cloud.machine.list", .object(args), nil, .script)
            machines += (page["machines"]?.arrayValue ?? []).compactMap(CloudMachine.init(next:))
            guard let next = page["next_cursor"]?.stringValue, !next.isEmpty else { return machines }
            cursor = next
        }
        return machines
    }

    func machineRecord(_ id: String) async throws -> CloudMachine {
        guard let machine = CloudMachine(next: try await appOps("cloud.machine.get", .object(["machine": .string(id)]), nil, .script))
        else { throw CloudAppOpFailure(code: "cmux.cloud.bad_response", message: "cloud.machine.get answered no machine") }
        return machine
    }

    func machineStatus(_ id: String) async throws -> (record: CloudMachine, stats: CloudMachineStats) {
        let record = try await machineRecord(id)
        return (record, CloudMachineStats(state: record.status.rawValue))
    }
}
