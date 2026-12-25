public import CmuxNextActions
public import CmuxNextCloud
public import CmuxNextControl
import CmuxNextDaemon
import Foundation

/// The read-only VM catalog actions. The Cloud app server scopes each request to the
/// signed-in team. Never publish a partial list or combine two teams across page turns.
@MainActor
public struct CloudMachineDiscovery {
    public struct Scope: Equatable {
        var account: CloudDiagnosticsReport.Account
        var userID: String?
        var platformUserID: String?
        var released: Bool

        public init(account: CloudDiagnosticsReport.Account, userID: String?, platformUserID: String?, released: Bool) {
            self.account = account
            self.userID = userID
            self.platformUserID = platformUserID
            self.released = released
        }

        var allowed: Bool { released && account.unavailable == nil && account.signedIn && userID != nil && platformUserID != nil }
    }

    private let listWait: Duration
    private let restore: @MainActor () async -> Void
    private let scope: @MainActor () -> Scope
    private let appOp: CloudAppOp
    private let rules: CloudHandlerRules
    private let errorText: @MainActor (any Error) -> String

    public init(listWait: Duration = .seconds(25), restore: @escaping @MainActor () async -> Void, scope: @escaping @MainActor () -> Scope,
                appOp: @escaping CloudAppOp, rules: CloudHandlerRules, errorText: @escaping @MainActor (any Error) -> String) {
        self.listWait = listWait
        self.restore = restore
        self.scope = scope
        self.appOp = appOp
        self.rules = rules
        self.errorText = errorText
    }

    public func install(into registry: ActionRegistry, unavailable: @escaping @MainActor () -> String?,
                        words: @escaping @MainActor (CloudHandlerRules.Said) -> String,
                        show: @escaping @MainActor (_ title: String, _ summary: String, _ details: String) -> Void) {
        registry.bindEffect("cloudListMachines", unavailable: unavailable) { [weak registry] _ in
            // task-owner: the deadline below cancels an unfinished list.
            let work: ActionResultWork = Task {
                let list = await read()
                let fields = list.fields(rules)
                guard fields["loaded"] != nil else { return .failure(ActionWorkFailure(refusal: .unavailable, reason: CloudStrings.failedTitle)) }
                return .success(fields)
            }
            // task-owner: the registry tracks this action until its network read resolves.
            let answer: ActionResultWork = Task {
                if let answer = await work.firstAnswer(within: listWait) { return answer }
                work.cancel()
                var pending = Inventory(scope: scope()).fields(rules)
                pending["pending"] = .bool(true)
                return .success(pending)
            }
            return track(answer, in: registry)
        }
        registry.bindEffect("palette.cloud.status", unavailable: unavailable) { [weak registry] invocation in
            guard let target = invocation.target, target.kind == .machine else { return .refused(CloudStrings.noMachine) }
            let byPerson = invocation.origin == .user
            // task-owner: the registry tracks this action until its network read resolves.
            let answer: ActionResultWork = Task {
                let list = await read()
                guard let machines = list.machines else {
                    return .failure(ActionWorkFailure(refusal: .unavailable, reason: list.error ?? CloudStrings.signInFirst))
                }
                guard let machine = Self.machine(target.id, in: machines) else {
                    return .failure(ActionWorkFailure(refusal: .notFound, reason: CloudStrings.noMachine))
                }
                let status = Self.status(machine, rules)
                if byPerson { show(CloudStrings.statusTitle, status.text, "") }
                return .success(status.fields)
            }
            return track(answer, in: registry)
        }
        registry.bindEffect("cloudDiagnostics", unavailable: { nil }) { [weak registry] invocation in
            let byPerson = invocation.origin == .user
            // task-owner: the registry tracks this action until its network read resolves.
            let answer: ActionResultWork = Task {
                let list = await read()
                let summary = words(list.summary(rules))
                let details = list.details
                if byPerson { show(CloudStrings.diagnosticsTitle, summary, details) }
                return .success(["summary": .string(summary), "details": .string(details)])
            }
            return track(answer, in: registry)
        }
    }

    /// The machine `name` means: its id, else the only one with that title. Two of one title are no answer.
    static func machine(_ name: String, in machines: [CloudMachine]) -> CloudMachine? {
        if let exact = machines.first(where: { $0.id == name }) { return exact }
        let titled = machines.filter { $0.title == name }
        return titled.count == 1 ? titled.first : nil
    }

    /// What the record says, in the words and fields of `cloud_handler_status`. The server has no live CPU or memory
    /// figures for these machines, so those fields stay out, as before.
    private static func status(_ machine: CloudMachine, _ rules: CloudHandlerRules) -> (text: String, fields: [String: ActionResultValue]) {
        var facts: [String: Any] = [
            "machineId": machine.id, "title": machine.title, "status": machine.shownStatus.rawValue, "state": machine.shownStatus.rawValue,
            "ipv4": machine.address?.ipv4 as Any, "desktop": machine.opensCarrierDesktop, "disk": machine.diskFacts as Any,
        ]
        if let failure = machine.lastChangeFailure { facts["failure"] = ["code": failure.code, "message": failure.message] }
        let reply = rules.ask("cloud_handler_status", ["status": facts.compacted])
        guard case .object(let fields)? = reply?["fields"].map(CloudHandlerRules.result) else { return (machine.title, [:]) }
        return (reply?["text"] as? String ?? machine.title, fields)
    }

    private func track(_ answer: ActionResultWork, in registry: ActionRegistry?) -> ActionEffect {
        registry?.track(result: answer)
        // action-wait-allow: only the Cloud server can report the signed-in team's current inventory.
        return .waiting(.network) {
            if case .failure(let failure) = await answer.value { return failure }
            return nil
        }
    }

    private func read() async -> Inventory {
        let before = scope()
        guard before.released, before.account.unavailable == nil else { return Inventory(scope: before) }
        await restore()
        guard !Task.isCancelled else { return Inventory(scope: before, error: CloudStrings.failedTitle) }
        let initial = scope()
        guard initial.allowed else { return Inventory(scope: initial, error: initial.account.signedIn ? CloudStrings.failedTitle : nil) }
        do {
            let machines = try await pages(for: initial)
            guard scope() == initial else { throw CancellationError() }
            return Inventory(scope: initial, machines: machines)
        } catch {
            let current = scope()
            guard current == initial else { return Inventory(scope: current, error: CloudStrings.failedTitle) }
            return Inventory(scope: current, error: errorText(error))
        }
    }

    private func pages(for initial: Scope) async throws -> [CloudMachine] {
        var machines: [CloudMachine] = []
        var args: [String: CmuxNextDaemon.JSONValue] = ["limit": .number(100)]
        var cursors = Set<String>()
        for _ in 0..<100 {
            try Task.checkCancellation()
            let page = try await appOp("cloud.machine.list", .object(args), nil, .script)
            guard scope() == initial else { throw CancellationError() }
            guard case .array(let rows)? = page["machines"], rows.count <= 100 else { throw CloudAPIError.decoding("machines") }
            for row in rows {
                guard let machine = CloudMachine(next: row), let status = row["status"]?.stringValue, !status.isEmpty else {
                    throw CloudAPIError.decoding("machine")
                }
                machines.append(machine)
            }
            switch page["next_cursor"] {
            case .null?: return machines
            case .string(let next)? where !next.isEmpty && next.count <= 512 && cursors.insert(next).inserted:
                args["cursor"] = .string(next)
            default: throw CloudAPIError.decoding("next_cursor")
            }
        }
        throw CloudAPIError.decoding("cloud.machine.list")
    }

    private struct Inventory {
        var scope: Scope
        /// nil means no authoritative list. Only a complete, empty response means zero machines.
        var machines: [CloudMachine]?
        var error: String?

        func fields(_ rules: CloudHandlerRules) -> [String: ActionResultValue] {
            let account = scope.account
            let rows: [[String: Any]] = (machines ?? []).map { machine in
                let facts: [String: Any] = [
                    "machineId": machine.id, "title": machine.title, "status": machine.shownStatus.rawValue,
                    "createdBy": machine.createdBy as Any, "createdAt": machine.createdAt?.timeIntervalSince1970 as Any,
                    "providerRunningSince": machine.runningSince?.timeIntervalSince1970 as Any,
                    "diskAllocatedMb": machine.size?.storageMb as Any, "disk": machine.diskFacts as Any,
                    "failure": machine.lastChangeFailure.map { ["code": $0.code, "message": $0.message] } as Any,
                    "pendingError": machine.pendingError.map { ["code": $0.code, "message": $0.text] } as Any,
                ]
                return facts.compacted
            }
            var list: [String: Any] = ["loaded": machines != nil, "team": account.teamID != nil,
                                       "signedIn": account.signedIn, "machines": rows]
            // AutoCloud compares the platform user with each creator. Sandbox account
            // scoping also needs the original sign-in user and team.
            if account.signedIn { list["user"] = scope.platformUserID }
            var fields = rules.fields("cloud_handler_machine_list", ["list": list])
            guard case .object(var identity)? = fields["account"] else { return [:] }
            identity["user_id"] = account.signedIn ? scope.userID.map(ActionResultValue.string) ?? .null : .null
            identity["team_id"] = account.signedIn ? account.teamID.map(ActionResultValue.string) ?? .null : .null
            fields["account"] = .object(identity)
            fields["last_error"] = error.map(ActionResultValue.string) ?? .null
            return fields
        }

        func summary(_ rules: CloudHandlerRules) -> CloudHandlerRules.Said {
            let account = scope.account
            let rows: [[String: String]] = (machines ?? []).map { machine in
                var row = ["title": machine.title]
                row["failure"] = machine.lastChangeFailure?.text ?? (machine.shownStatus == .failed ? CloudStrings.failedTitle : nil)
                return row
            }
            let facts: [String: Any] = [
                "unavailable": (account.unavailable ?? error) as Any, "signedIn": account.signedIn,
                "accountLabel": CloudDiagnosticsReport.accountLabel(account), "machines": rows,
            ]
            let answer = rules.ask("cloud_handler_diagnostics", facts.compacted)
            return CloudHandlerRules.decodeSaid(answer?["summary"] ?? NSNull())
        }

        var details: String {
            var account = scope.account
            account.lastError = error
            return CloudDiagnosticsReport.details(account, machines: (machines ?? []).map { machine in
                .object(["id": .string(machine.id), "title": .string(machine.title), "status": .string(machine.shownStatus.rawValue)])
            })
        }
    }
}
