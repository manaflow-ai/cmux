import AppKit
import CmuxNextAccounts
import CmuxNextActions
import CmuxNextCloud
import CmuxNextCloudUI
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextPalette
import CmuxNextSidebar
import CmuxNextWakeups

// Shared support for per-machine actions.
extension CloudHandlers {
    static func deliverSecrets(_ invocation: ActionInvocation, _ context: AppActionContext) throws {
        // The arguments first. A bare `--repo` (no value) arrives as `true`: refuse it, never deliver the global
        // values instead.
        let repo = try KeychainSecrets().repo(invocation), names = try KeychainSecrets().names(invocation)
        // An own machine (an SSH machine or an acpmux peer) over ssh, with the names the person gives
        // (CloudHandlers+OwnMachineSecrets).
        if let target = invocation.target, target.kind == .machine, !isCloudMachine(target.id, context) {
            if names != nil || sshMachine(target.id, context) != nil { return try deliverSecretsToOwnMachine(target.id, names: names, repo: repo, context) }
            // No names and no SSH machine by that id is a Cloud machine the app does not hold yet: the bind confirms it by its own
            // record and runs again (``CloudMachineConfirm/run(_:_:_:gone:body:_:)``), never the own-machine route's "unknown machine".
            throw context.services.cloud.confirm.missed(target.id, .notFound(CloudStrings.unknownMachine(target.id)))
        }
        // A Cloud machine's names are the ones its machine config declares.
        guard names == nil else { throw ActionFailure(message: CloudStrings.secretNamesOnCloudMachine) }
        if let reason = context.services.cloud.unavailableReason ?? (context.services.cloud.isSignedIn ? nil : CloudStrings.signInFirst) {
            throw ActionFailure(message: reason)
        }
        let cloud = context.services.cloud, work = context.services.work, session = try machine(invocation, context)
        guard session.allows(.exec) else { throw operationUnavailable }
        let machineID = session.machineID, home = FileManager.default.homeDirectoryForCurrentUser
        let ledgerURL = cloud.paths.root.appendingPathComponent("secret-ledger.json", isDirectory: false)
        // One delivery per machine at a time (plan, delivery and ledger together): an older run that
        // finished after a newer one would leave the older values on the machine but the newer in the ledger.
        // Not beside an own-machine delivery, which may reach this same machine over ssh.
        guard !cloud.deliveringSecrets.contains(ownMachineDeliveryKey), cloud.deliveringSecrets.insert(machineID).inserted else { throw ActionFailure(message: CloudStrings.secretsDeliveryRunning) }
        // A delivery waits for the machine's carrier (up to 180 s), past the CLI's result deadline:
        // the answer is then `pending`, the delivery goes on, and running the command again says how it ended
        // (`unchanged` once delivered, or that one is still running).
        let pending: [String: ActionResultValue] = ["machine_id": .string(machineID), "status": .string("delivering"),
                                                    "check": .string("cmux cloud deliver-secrets --target machine:\(machineID)")]
        result("deliver Cloud secrets", context, pendingAfter: .seconds(30), pending: pending) {
            defer { cloud.deliveringSecrets.remove(machineID) }
            let read = { (path: String) in (try? await cloud.machineAPI.readFile(machineID, path: path)).flatMap { Data(base64Encoded: $0.dataBase64) } }
            guard let declared = CloudMachineSecrets.declared(status: await read(CloudMachineConfig.statusPath)) else {
                throw ActionFailure(message: CloudStrings.machineConfigNotApplied)
            }
            // This build's index (BuildStatePaths: a DEV build's own), the file `cmux cloud secret` writes.
            let indexURL = BuildStatePaths.cloudSecretsIndex(environment: ProcessInfo.processInfo.environment, home: home)
            // Never through a link, never waiting on a FIFO, bounded: the files lane is shared.
            let (index, ledgerFile) = try await work.run(.userBlocking, mayBlock: .files) {
                (CloudMachineSecrets.read(indexURL.path), CloudMachineSecrets.read(ledgerURL.path))
            }
            // A damaged or unreadable index is not "no secrets": delivering then would clear the machine's set.
            guard let stored = CloudMachineSecrets.index(from: index) else {
                throw ActionFailure(message: CloudStrings.secretIndexUnreadable(indexURL.path))
            }
            // The person picks the scope. When the machine says it holds a repo that has its own values
            // here, delivering global ones without a word would be the wrong values: ask for --repo.
            if repo == nil, let claimed = CloudMachineSecrets.claimedRepo(record: await read(CloudMachineBootstrap.directory + "/repo.json")),
               CloudMachineSecrets.hasRepoValues(for: declared, repo: claimed, index: stored) {
                throw ActionFailure(message: CloudStrings.secretRepoNeeded(claimed))
            }
            let (items, missing) = CloudMachineSecrets.plan(declared: declared, repo: repo, index: stored)
            let ledger = CloudMachineSecrets.Ledger(file: ledgerFile)
            var answer: [String: ActionResultValue] = ["machine_id": .string(machineID), "declared": .array(declared.map(ActionResultValue.string)),
                                                       "missing": .array(missing.map(ActionResultValue.string))]
            guard !ledger.isCurrent(items, on: machineID) else {
                answer["status"] = .string("unchanged")
                return answer
            }
            let values = try await CloudChatEnv.withChatValues(KeychainSecrets().values(items), machine: machineID, root: cloud.paths.root) // and chats' variables (CloudChatEnv)
            // Sealed on this Mac to the machine's daemon key and opened only there (`cmux carrier secrets`):
            // no value crosses the platform, a file API, a terminal or a log.
            let delivered = try await cloud.machineAPI.deliverSealedSecrets(machineID, values: values)
            guard case .wrote(let count) = delivered else {
                throw ActionFailure(message: CloudStrings.secretsNotDelivered(Self.sealedReason(delivered)))
            }
            // The values are on the machine either way; a ledger not written only means the next run delivers again.
            try? await work.run(.userBlocking, mayBlock: .files) { try CloudMachineSecrets.Ledger.record(items, on: machineID, at: ledgerURL) }
            answer["status"] = .string("delivered")
            answer["delivered"] = .array(items.map { .string($0.name) })
            answer["written"] = .int(count)
            answer["next"] = .string("cmux cloud apply-machine-config --target machine:\(machineID)")
            return answer
        }
    }

    /// A sealed delivery's failure as its fixed code: the machine's refusal (`bad-name`, `replay`, `busy`)
    /// or the step that failed. Never a value or a machine's own text.
    static func sealedReason(_ answer: CloudDaemon.SealedDelivery) -> String {
        switch answer {
        case .wrote: "unexpected"
        case .failed(let code, let refusal, _): refusal ?? code
        }
    }

    private static var operationUnavailable: ActionFailure {
        ActionFailure(message: String(localized: "cloud.operationUnavailable",
            defaultValue: "This action is unavailable for this Cloud machine.", bundle: .module.inAppLanguage))
    }

    /// A machine change (resize, snapshot, template, restore, fork): an agent's or a script's restore or fork waits for the person's Allow (``CloudChangeRuns``), Don't Allow a refusal, its other changes run at once (``CloudChangeRuns/gate(_:)``, Rust's rule) with no toast, only a log line; a person's own run goes as before, `sheet` showing its answer.
    static func change(_ label: String, _ id: ActionID, _ invocation: ActionInvocation, _ registry: ActionRegistry, _ context: AppActionContext, sheet: Bool = false, pending: [String: ActionResultValue],
                       ask: CloudChangeRuns.Ask? = nil, _ work: @escaping @MainActor (_ allow: @escaping @MainActor () async -> Bool) async throws -> CloudAnswer) {
        let wait = sheet ? snapshotAnswerWait : machineAnswerWait, allow = allows(id, invocation, registry, context)
        if origin(of: invocation) == .user { if sheet { answer(label, invocation, context, pendingAfter: wait, pending: pending) { try await work(allow) } } else { result(label, context, pendingAfter: wait, pending: pending) { try await work(allow).fields } }; return }
        let gate = CloudChangeRuns.gate(id.rawValue), key = CloudChangeRuns.key(action: id.rawValue, machine: (try? machine(invocation, context))?.machineID ?? "", arguments: invocation.arguments, caller: invocation.callerAgentSession, account: context.services.cloud.account)
        result(label, context) {
            do { return try await context.services.cloud.machineChanges.run(key, within: wait, pending: pending, ask: CloudChangeRuns.ask(asks: gate.asks, ask ?? { allows(id, invocation, registry, context, shown: $0) })) { allow in
                let answer = try await work(allow); CloudChangeRequest(machine: (try? machine(invocation, context))?.machine.title, arguments: invocation.arguments).noticed(id.rawValue, title: registry.descriptor(for: id)?.title ?? id.rawValue, toast: gate.toast, in: window(context)) { context.services.cloud.logger.notice("cloud change: \($0, privacy: .public)") }; return sheet ? answer.fields.merging(["text": .string(answer.text)]) { field, _ in field } : answer.fields } } catch CloudMachineCreateFlow.Failure.declined { throw ActionFailure(message: CloudChangeRequest.declined) }
        }
    }

    /// A machine action's `action.run` result: the machine's id and the `--target` that names it
    /// in the next command, plus `extra`.
    static func machineFields(_ machineID: String, _ extra: [String: ActionResultValue] = [:]) -> [String: ActionResultValue] {
        CloudHandlerRules().machineFields(machineID, extra)
    }

}
