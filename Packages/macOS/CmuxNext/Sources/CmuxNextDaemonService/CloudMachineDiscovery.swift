public import CmuxNextActions
public import CmuxNextCloud
public import CmuxNextControl
import CmuxNextDaemon
import Foundation

/// The VM catalog actions: the list, one machine's status, and pause and resume. The platform answers one team
/// per request, and a person looks for a machine, not for the team it is in: so both of the person's lists are read, the
/// selected team's first and then the personal one, at the same time. Never publish a partial list, or one read across a
/// change of account or team.
@MainActor
public struct CloudMachineDiscovery {
    public struct Scope: Equatable {
        var account: CloudDiagnosticsReport.Account
        var userID: String?
        var platformUserID: String?
        var released: Bool
        var teams: [Team]

        /// `team` is the selected team's id on the platform. A device kept to a managed team shows that team only.
        public init(account: CloudDiagnosticsReport.Account, userID: String?, platformUserID: String?, released: Bool, team: String?, managed: Bool) {
            // The app names the personal team by its platform id, every other team by its sign-in id.
            let shared = account.teamID.map { !CloudAccessToken.isTeam($0) } ?? false
            teams = (shared ? team.map { [Team(id: $0, name: account.teamName ?? $0)] } ?? [] : []) + (managed ? [] : [Team()])
            self.account = account
            self.userID = userID
            self.platformUserID = platformUserID
            self.released = released
        }

        var allowed: Bool { released && account.unavailable == nil && account.signedIn && userID != nil && platformUserID != nil && !teams.isEmpty }
    }

    /// One list to read. No id means the personal one, where this app makes its machines.
    struct Team: Equatable, Sendable {
        var id: String?
        var name: String?
    }

    private let listWait: Duration
    /// A change that takes longer than this answers `pending` and goes on.
    private let changeWait: Duration
    private let restore: @MainActor () async -> Void
    private let scope: @MainActor () -> Scope
    private let appOp: CloudAppOp
    private let teamCall: @MainActor (_ team: String) -> CloudApprovalAnswer.Call
    private let exec: CloudExec
    private let held: @MainActor (ActionInvocation, String) -> String?
    private let rules: CloudHandlerRules
    private let errorText: @MainActor (any Error) -> String

    /// One command on a machine, as the signed-in person in the team the machine is in; nil is the personal one.
    /// A person who holds the machine's computer keeps an agent's commands out (`held`).
    public typealias CloudExec = @MainActor (_ machine: String, _ command: String, _ team: String?) async throws -> CloudExecResult

    public init(listWait: Duration = .seconds(25), changeWait: Duration = .seconds(30), restore: @escaping @MainActor () async -> Void, scope: @escaping @MainActor () -> Scope,
                appOp: @escaping CloudAppOp, teamCall: @escaping @MainActor (_ team: String) -> CloudApprovalAnswer.Call,
                exec: @escaping CloudExec, held: @escaping @MainActor (ActionInvocation, String) -> String?, rules: CloudHandlerRules, errorText: @escaping @MainActor (any Error) -> String) {
        self.listWait = listWait
        self.changeWait = changeWait
        self.restore = restore
        self.scope = scope
        self.appOp = appOp
        self.teamCall = teamCall
        self.exec = exec
        self.held = held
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
        bindChange("cloudPauseMachine", Change(op: "cloud.machine.pause", doing: "pausing", done: .paused), registry, unavailable)
        bindChange("cloudResumeMachine", Change(op: "cloud.machine.start", doing: "starting", done: .running), registry, unavailable)
        registry.bindEffect("cloudExec", unavailable: unavailable) { [weak registry] invocation in
            guard let target = invocation.target, target.kind == .machine else { return .refused(CloudStrings.noMachine) }
            let byPerson = invocation.origin == .user
            guard case .string(let command)? = invocation.arguments["command"], !command.isEmpty else { return .refused(CloudStrings.failedTitle) }
            // task-owner: the registry tracks this action until the command ends or its own time limit passes.
            let answer: ActionResultWork = Task {
                let list = await read()
                guard let machines = list.machines else {
                    return .failure(ActionWorkFailure(refusal: .unavailable, reason: list.error ?? CloudStrings.signInFirst))
                }
                guard let machine = Self.machine(target.id, in: machines), let team = list.team(of: machine) else {
                    return .failure(ActionWorkFailure(refusal: .notFound, reason: CloudStrings.noMachine))
                }
                if let reason = held(invocation, machine.id) { return .failure(ActionWorkFailure(refusal: .unavailable, reason: reason)) }
                do {
                    let ran = try await exec(machine.id, command, team.id)
                    if byPerson { show(machine.title, command, ran.stdout + ran.stderr) }
                    return .success(["machine_id": .string(machine.id), "exit_code": .int(ran.exitCode),
                                     "stdout": .string(ran.stdout), "stderr": .string(ran.stderr)])
                } catch { return .failure(ActionWorkFailure(errorText(error))) }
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

    /// `vm pause` or `vm resume`.
    private struct Change {
        var op: String
        /// The status while the server works on it, and when it is done.
        var doing: String
        var done: CloudMachine.Status
    }

    private func bindChange(_ id: ActionID, _ change: Change, _ registry: ActionRegistry, _ unavailable: @escaping @MainActor () -> String?) {
        registry.bindEffect(id, unavailable: unavailable) { [weak registry] invocation in
            guard let target = invocation.target, target.kind == .machine else { return .refused(CloudStrings.noMachine) }
            // task-owner: the registry tracks this action until the server answers or `changeWait` passes.
            let answer: ActionResultWork = Task {
                let list = await read()
                guard let machines = list.machines else {
                    return .failure(ActionWorkFailure(refusal: .unavailable, reason: list.error ?? CloudStrings.signInFirst))
                }
                guard let machine = Self.machine(target.id, in: machines), let team = list.team(of: machine) else {
                    return .failure(ActionWorkFailure(refusal: .notFound, reason: CloudStrings.noMachine))
                }
                let pending = rules.machineFields(machine.id, ["status": .string(change.doing), "pending": .bool(true)])
                let done = rules.machineFields(machine.id, ["status": .string(change.done.rawValue)])
                if machine.shownStatus == change.done { return .success(done) }
                // task-owner: the change itself; it goes on after `pending` was answered, as the server does.
                let work: ActionResultWork = Task {
                    do { try await run(change.op, machine.id, in: team) } catch { return .failure(ActionWorkFailure(errorText(error))) }
                    return .success(done)
                }
                return await work.firstAnswer(within: changeWait) ?? .success(pending)
            }
            return track(answer, in: registry)
        }
    }

    /// Asks for one change in the team the machine is in. The platform answers when the provider has done it; an answer
    /// it cannot give in time is asked for again under the same key, which joins the change already under way.
    private func run(_ op: String, _ machine: String, in team: Team) async throws {
        let key = UUID().uuidString, args = CmuxNextDaemon.JSONValue.object(["machine": .string(machine)]), attempts = 3
        for attempt in 1...attempts {
            do {
                if let id = team.id { _ = try await asPerson("v1/ops", op, args, team: id, key: key) }
                else { _ = try await appOp(op, args, key, .user) }
                return
            } catch let failure as CloudAppOpFailure where failure.code.hasSuffix(".indeterminate") && attempt < attempts {}
        }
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
            // task-owner: this read awaits each of them in turn, and ends them all when it ends.
            let reads = initial.teams.map { team in Task { try await pages(of: team, for: initial) } }
            defer { for read in reads { read.cancel() } }
            var lists: [[CloudMachine]] = []
            for read in reads {
                lists.append(try await withTaskCancellationHandler { try await read.value } onCancel: { read.cancel() })
            }
            guard scope() == initial else { throw CancellationError() }
            return Inventory(scope: initial, lists: lists)
        } catch {
            let current = scope()
            guard current == initial else { return Inventory(scope: current, error: CloudStrings.failedTitle) }
            return Inventory(scope: current, error: errorText(error))
        }
    }

    /// One page of `team`'s list. This Mac's own Cloud credential acts in the personal team only, so another team's list
    /// is asked for as the signed-in person; the platform checks that they are a member.
    private func page(_ args: CmuxNextDaemon.JSONValue, of team: Team) async throws -> CmuxNextDaemon.JSONValue {
        guard let id = team.id else { return try await appOp("cloud.machine.list", args, nil, .script) }
        return try await asPerson("v1/read", "cloud.machine.list", args, team: id)
    }

    /// One op in `team` as the signed-in person: a `v1/read`, or a `v1/ops` change under `key`.
    private func asPerson(_ path: String, _ op: String, _ args: CmuxNextDaemon.JSONValue, team: String, key: String? = nil) async throws -> CmuxNextDaemon.JSONValue {
        var body: [String: CmuxNextDaemon.JSONValue] = ["op": .string(op), "params": args]
        body["idempotency_key"] = key.map { .string($0) }
        let data = try await teamCall(team)(path, try await Self.json(of: .object(body)))
        guard let reply = await Self.value(in: data) else { throw CloudAPIError.decoding(op) }
        if let value = reply["value"] { return value }
        let refusal = reply["error"] ?? reply
        guard let code = refusal["code"]?.stringValue else { throw CloudAPIError.decoding(op) }
        throw CloudAppOpFailure(code: code, message: refusal["message"]?.stringValue ?? code)
    }

    /// A request's JSON and an answer's, off the main actor: a page has up to 100 machines.
    @concurrent private nonisolated static func json(of value: CmuxNextDaemon.JSONValue) async throws -> Data { try JSONEncoder().encode(value) }
    @concurrent private nonisolated static func value(in data: Data) async -> CmuxNextDaemon.JSONValue? { try? JSONDecoder().decode(CmuxNextDaemon.JSONValue.self, from: data) }

    private func pages(of team: Team, for initial: Scope) async throws -> [CloudMachine] {
        var machines: [CloudMachine] = []
        var args: [String: CmuxNextDaemon.JSONValue] = ["limit": .number(100)]
        var cursors = Set<String>()
        for _ in 0..<100 {
            try Task.checkCancellation()
            let page = try await page(.object(args), of: team)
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
        /// Each of the scope's teams' machines, in that order. nil means no authoritative list. Only a complete, empty
        /// response means zero machines.
        var lists: [[CloudMachine]]?
        var error: String?

        var machines: [CloudMachine]? { lists.map { $0.flatMap { $0 } } }

        func team(of machine: CloudMachine) -> Team? {
            zip(scope.teams, lists ?? []).first { $1.contains { $0.id == machine.id } }?.0
        }

        func fields(_ rules: CloudHandlerRules) -> [String: ActionResultValue] {
            guard let lists else { return fields(rules, nil, shared: scope.teams.first?.id != nil) }
            var all: [String: ActionResultValue] = [:]
            var rows: [ActionResultValue] = []
            for (team, machines) in zip(scope.teams, lists) {
                let part = fields(rules, machines, shared: team.id != nil)
                guard case .array(let listed)? = part["machines"] else { return [:] }
                if all.isEmpty { all = part }
                rows += listed.map { row in
                    guard let id = team.id, case .object(var row) = row else { return row }
                    row["team_id"] = .string(id)
                    row["team"] = .string(team.name ?? id)
                    return .object(row)
                }
            }
            all["machines"] = .array(rows)
            all["count"] = .int(rows.count)
            return all
        }

        private func fields(_ rules: CloudHandlerRules, _ machines: [CloudMachine]?, shared: Bool) -> [String: ActionResultValue] {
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
            var list: [String: Any] = ["loaded": machines != nil, "team": shared,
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
