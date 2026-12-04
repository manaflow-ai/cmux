package import CmuxNextActions
package import CmuxNextCloud
import CmuxNextCloudStart
import CmuxNextWakeups
package import Foundation

/// The named or automatic destination and the agent a Cloud session should open.
package struct CloudStartSessionRequest: Equatable {
    package struct Refusal: Error { package let message: String }

    package var machineID: String?
    package var name: String?
    package var agent: String
    package var cwd: String?
    package var fromFolder: String?
    package var model: String?
    /// The machines ``preflight(setup:scheme:refreshNamed:heldRefusal:)`` found signed in to Claude: ``launchReadiness(setup:machine:)``
    /// takes a yes from it instead of asking the machine again (each ask is a round trip on its link). Not part of the run's identity.
    package var claudeSignedIn: Set<String> = []
    /// What ``preflight(setup:scheme:refreshNamed:heldRefusal:)`` chose (cmux#73990): the start's own read after the connect
    /// answers from it (``cachedReadiness(machine:)``) instead of reading the same again.
    package var readiness: Readiness?

    package init(machineID: String? = nil, name: String? = nil, agent: String, cwd: String? = nil,
                 fromFolder: String? = nil, model: String? = nil) {
        (self.machineID, self.name, self.agent, self.cwd, self.fromFolder, self.model) = (machineID, name, agent, cwd, fromFolder, model)
    }

    /// The run's arguments, checked: `--agent` is a harness id, `--cwd` an absolute folder, `--from-folder` one on this Mac.
    @MainActor package static func parse(_ invocation: ActionInvocation, fromFolder: (ActionInvocation, String?) throws -> String?) throws -> Self {
        let checked = CloudStartCore().launchRun(agent: invocation["agent"]?.stringValue, cwd: invocation["cwd"]?.stringValue, name: invocation["name"]?.stringValue,
                                                 model: invocation["model"]?.stringValue, machineId: invocation.target.flatMap { $0.kind == .machine ? $0.id : nil })
        switch checked {
        case .failure(let invalid): throw Refusal(message: invalid == .cwd ? CloudStartSessionStrings.cwdInvalid : CloudStartSessionStrings.agentInvalid)
        case .success(let run): // the machine checks the model
            return Self(machineID: run.machineId, name: run.name, agent: run.agent, cwd: run.cwd, fromFolder: try fromFolder(invocation, run.cwd), model: run.model)
        }
    }

    /// The command that asks for this again, every word as the shell reads it back.
    package var command: String {
        CloudStartCore().launchCommand(.init(machineId: machineID, name: name, agent: agent, cwd: cwd, fromFolder: fromFolder, model: model))
    }

    package func asked(machine: String) -> CloudStartSessionStrings.Asked {
        CloudStartSessionStrings.Asked(machine: machine, agent: agent, command: command)
    }

    package var destinationName: String { name ?? "cloud-chats" }

    @MainActor package static func skipNamedRefresh() async {}

    @MainActor package func preflight(setup: CloudSetup, scheme: String, refreshNamed: @MainActor () async throws -> Void = Self.skipNamedRefresh,
                                     heldRefusal: (String) -> String? = { _ in nil }) async throws -> Self {
        if agent == "claude", machineID == nil, name != nil { try await refreshNamed() }
        let (initialChoice, initialRefusal) = await setup.launchReadiness(harness: agent, model: model, readyClaude: false, reuse: true)
        let signedIn: [String]
        let choice: CloudSetup.Choice
        let refusal: CloudSetup.Refusal?
        if agent == "claude", initialRefusal != nil {
            signedIn = await setup.readyClaudeMachines(machine: machineID, name: machineID == nil ? name : nil)
            (choice, refusal) = signedIn.isEmpty
                ? (initialChoice, initialRefusal)
                : await setup.launchReadiness(harness: agent, model: model, readyClaude: true, reuse: true)
        } else {
            signedIn = []
            (choice, refusal) = (initialChoice, initialRefusal)
        }
        let ready = signedIn.first
        let named = agent == "claude" ? setup.claudeMachine(named: destinationName) : nil
        let candidate = machineID ?? ready ?? named
        var request = self
        request.claudeSignedIn = Set(signedIn)
        request.readiness = (choice, refusal)
        if machineID == nil, name == nil, choice == .claudeMachineLogin { request.machineID = ready }
        if let id = request.machineID ?? (name == nil && refusal != nil ? candidate : nil),
           let held = heldRefusal(id) { throw Refusal(message: held) }
        if let refusal, agent != "claude" || candidate == nil || (machineID == nil && name == nil) {
            throw Refusal(message: setupRequired(refusal, scheme: scheme, machine: candidate))
        }
        return request
    }

    /// Both setup and placement use only the current list to resolve a name.
    /// `failure`: why the list read failed (the service's last list error or why Cloud cannot run), or nil; a refusal
    /// names it instead of guessing that a machine by the name may exist.
    /// A read that did not land is read again `reread.tries` times, each after `reread.pause(attempt)`, before the start
    /// refuses: production 2026-12-01, 4 of 11 new Cloud chats stopped here in 6 to 46 s on a busy team's list (the
    /// server overloaded, or a read another refresh superseded, which said "may already exist").
    package struct ListReread {
        package var tries: Int
        package var pause: @MainActor (Int) async -> Void
        package init(tries: Int, pause: @escaping @MainActor (Int) async -> Void) { (self.tries, self.pause) = (tries, pause) }
        /// Two more reads, about 1 s then 3 s apart (a failed read's backoff, never a poll).
        package static let standard = ListReread(tries: 2) { attempt in
            var backoff = Backoff(initial: .seconds(1), maximum: .seconds(3), multiplier: 3)
            for _ in 0..<attempt { _ = backoff.next() }
            try? await backoff.wait(owner: "cloud.start.list")
        }
    }

    @MainActor package func requireFreshNamedList(
        isFresh: () -> Bool, refresh: @MainActor () async -> Void, check: () throws -> Void,
        failure: () -> String? = { nil }, reread: ListReread? = nil
    ) async throws {
        if !isFresh() { await refresh() }
        for attempt in 0..<(reread?.tries ?? 0) where !isFresh() && !Task.isCancelled {
            try check(); await reread?.pause(attempt); await refresh()
        }
        try check()
        guard isFresh() else {
            let asked = asked(machine: destinationName)
            if let reason = failure()?.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "."))), !reason.isEmpty {
                throw Refusal(message: CloudStartSessionStrings.listFailed(asked, reason: reason))
            }
            throw Refusal(message: CloudStartSessionStrings.listUnread(asked))
        }
    }

    @MainActor package func freshNamedMachine<Machine>(
        isFresh: () -> Bool, refresh: @MainActor () async -> Void, check: () throws -> Void,
        find: (String) -> Machine?
    ) async throws -> Machine? {
        try await requireFreshNamedList(isFresh: isFresh, refresh: refresh, check: check)
        return find(destinationName)
    }

    package typealias Readiness = (choice: CloudSetup.Choice, refusal: CloudSetup.Refusal?)

    /// ``launchReadiness(setup:machine:)`` read once: the answer of `ahead` (the same read, begun beside the connect) when there is one.
    @MainActor package func launchReadiness(setup: CloudSetup, machine: String, ahead: Task<Readiness, Never>?) async -> Readiness {
        if let cached = cachedReadiness(machine: machine) { return cached }
        guard let ahead else { return await launchReadiness(setup: setup, machine: machine) }
        return await withTaskCancellationHandler(operation: { await ahead.value }, onCancel: { ahead.cancel() })
    }

    /// The folder's size check (`start-chat-preflight`, a CLI spawn that reads the folder), begun now so it runs beside
    /// the setup checks; nil without a `--from-folder` or a CLI. ``sizeRefusal(_:)`` takes its answer.
    package func sizing(cli: URL?) -> CloudStartPreflight? {
        fromFolder.flatMap { local in cli.map { CloudStartPreflight(root: local, cli: CloudMoveCLI(binary: $0)) } }
    }

    /// The size check's refusal (past the copy's limits, or past the largest machine), before any machine; nil when it passed.
    package func sizeRefusal(_ sizing: CloudStartPreflight?) async -> String? {
        guard let sizing else { return nil }
        do { _ = try await CloudStartPreflight.answer(sizing, root: sizing.root, cli: sizing.cli).size(folder: CloudMoveCLI.shownFolder(sizing.root)) } catch {
            return (error as? CloudMoveCLI.StartChatPreflightRefusal)?.message
        }
        return nil
    }

    /// Preflight's answer when it holds for `machine`: it refused nothing, and it read no machine's Claude login or read
    /// `machine`'s. Else nil: the start reads again (a new machine's login is read over its link, after the connect).
    package func cachedReadiness(machine: String) -> Readiness? {
        guard let readiness, readiness.refusal == nil, claudeSignedIn.isEmpty || claudeSignedIn.contains(machine) else { return nil }
        return readiness
    }

    @MainActor package func launchReadiness(setup: CloudSetup, machine: String) async -> Readiness {
        if let cached = cachedReadiness(machine: machine) { return cached }
        let initial = await setup.launchReadiness(harness: agent, model: model, readyClaude: false, reuse: true)
        guard agent == "claude", initial.refusal != nil else { return initial }
        var ready = claudeSignedIn.contains(machine)
        if !ready { ready = await setup.readyClaudeMachines(machine: machine).contains(machine) }
        return ready ? await setup.launchReadiness(harness: agent, model: model, readyClaude: true, reuse: true) : initial
    }

    /// The run as asked: what ``preflight(setup:scheme:refreshNamed:heldRefusal:)`` read on the way (``claudeSignedIn``) is no part of it.
    package static func == (lhs: Self, rhs: Self) -> Bool {
        (lhs.machineID, lhs.name, lhs.agent, lhs.cwd, lhs.fromFolder, lhs.model) == (rhs.machineID, rhs.name, rhs.agent, rhs.cwd, rhs.fromFolder, rhs.model)
    }

    package func setupRequired(_ refused: CloudSetup.Refusal, scheme: String, machine: String?) -> String {
        var link = URLComponents()
        link.scheme = scheme
        link.host = "settings"
        link.path = "/" + refused.settingsRow.replacingOccurrences(of: ".", with: "/")
        if let machine { link.queryItems = [URLQueryItem(name: "machine", value: machine)] }
        else if refused.family == "claude", let name { link.queryItems = [URLQueryItem(name: "machineName", value: name)] }
        let explainLocalLogin = refused.family != "claude" && refused.localLogin
        return CloudStartSessionStrings.setupRequired(agent: agent, family: refused.family, localLogin: explainLocalLogin,
                                                      link: link.string ?? "", command: command, gatewayTeam: refused.gateway?.team,
                                                      gatewayCode: refused.gateway.map { $0.errorCode ?? "not_serving" })
    }
}
