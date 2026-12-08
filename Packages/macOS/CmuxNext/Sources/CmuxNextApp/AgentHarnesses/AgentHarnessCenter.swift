import CmuxNextAgentPane
import CmuxNextPages
import CmuxNextAgentUpdates
import CmuxNextHomeModel
import CmuxNextSettings
import Foundation
import Observation

/// The app's one path to the acpmux harness operations (BRING-YOUR-OWN-HARNESS H1, H2): the
/// `agent.harness.*` actions (palette, CLI, MCP) and Settings > Agents call these methods, so
/// each gesture runs the same daemon request with the same refusals. The daemon owns the profile
/// files; this type keeps only what Settings draws (the list, the last registry answer, doctor
/// results and the last removal for Undo), refreshed after each change and on the daemon's
/// `_acpmux/harnesses_changed` while Settings watches. No polling.
@MainActor
@Observable
final class AgentHarnessCenter {
    private(set) var updates: AgentCLIUpdateActions?
    /// What Settings draws (`cmux.settings.agents.state`).
    private(set) var pageState: JSONValue = ["status": "loading", "harnesses": .array([])]

    @ObservationIgnored private let environment: @MainActor () -> AcpmuxEnvironment?
    @ObservationIgnored private var list: JSONValue?
    @ObservationIgnored private var status = "loading"
    @ObservationIgnored private var message: String?
    /// False once the daemon answered "no such method" to a manage request (an older acpmux):
    /// Settings then shows the CLI commands instead of the buttons.
    @ObservationIgnored private var manages = true
    @ObservationIgnored private var registry: JSONValue?
    @ObservationIgnored private var doctors: [String: JSONValue] = [:]
    @ObservationIgnored private var removed: JSONValue?
    @ObservationIgnored private var watchers = 0
    @ObservationIgnored private var watch: Task<Void, Never>?
    /// SF Symbol images for Settings' harness icons (`agents.run {action: "symbol"}`).
    @ObservationIgnored let symbols = HarnessSymbolImages()

    init(environment: @escaping @MainActor () -> AcpmuxEnvironment?) {
        self.environment = environment
    }

    convenience init(services: AppServices) {
        self.init(environment: { [weak services] in services.flatMap(QuitAgents.environment) })
        updates = AgentCLIUpdateActions(services: services)
    }

    /// The backup of the last removal this app made, for Undo and `agent.harness.restore`.
    var lastRemovedBackup: String? { removed?["backup"]?.stringValue }

    // MARK: Operations

    /// The harness list again (`_acpmux/harnesses`).
    func refresh() async {
        do {
            list = try await call(.list)
            status = "ready"
            message = nil
        } catch {
            status = "unreachable"
            message = Self.text(error)
        }
        publish()
    }

    /// The ACP Registry's agents (`_acpmux/registry`); `refresh` fetches it now.
    @discardableResult
    func loadRegistry(refresh: Bool = false) async throws -> JSONValue {
        let answer = try await manage(.registry, refresh ? ["refresh": true] : [:])
        registry = answer
        publish()
        return answer
    }

    /// Writes a profile (`_acpmux/harness/add`); the list follows.
    @discardableResult
    func add(_ request: AgentHarnessAddRequest) async throws -> JSONValue {
        let answer = try await manage(.add, request.params)
        removed = nil
        await refresh()
        return answer
    }

    /// Moves a user profile aside (`_acpmux/harness/remove`); the answer's `backup` restores it.
    @discardableResult
    func remove(id: String, endpointRevision: String? = nil) async throws -> JSONValue {
        let answer = try await manage(.remove, ["id": id, "endpointRevision": endpointRevision].compactMapValues { $0 })
        removed = ["id": .string(id), "backup": answer["backup"] ?? .null]
        doctors[id] = nil
        await refresh()
        return answer
    }

    /// Puts a removed profile back (`_acpmux/harness/restore`).
    @discardableResult
    func restore(backup: String) async throws -> JSONValue {
        let answer = try await manage(.restore, ["backup": backup])
        if removed?["backup"]?.stringValue == backup { removed = nil }
        await refresh()
        return answer
    }

    /// Sets a user profile's icon (`_acpmux/harness/icon`); the list, with each harness's new
    /// `iconSpec`, follows. A nil change is a request Settings made without a value.
    @discardableResult
    func setIcon(id: String, change: AgentHarnessIconChange?) async throws -> JSONValue {
        guard let change else { throw PageError.invalidParams("give icon, data or clear") }
        let answer = try await manage(.icon, change.params(id: id))
        await refresh()
        return answer
    }

    /// Starts the harness and runs the ACP handshake (`_acpmux/harness/doctor`); Settings shows
    /// the steps. `noPrompt` stops after session/new (no model call); otherwise the check sends one
    /// real hello turn (`prompt: true`), what the Chief editor needs before it saves a backend (`extra`: `chief`, `chiefId`).
    @discardableResult
    func doctor(id: String, noPrompt: Bool = false, extra: [String: any Sendable] = [:]) async throws -> JSONValue {
        doctors[id] = ["running": true]
        publish()
        do {
            let answer = try await manage(.doctor, extra.merging(noPrompt ? ["id": id, "noPrompt": true] : ["id": id, "prompt": true]) { $1 })
            doctors[id] = answer
            publish()
            return answer
        } catch {
            doctors[id] = ["ok": false, "steps": .array([["name": "doctor", "ok": false, "detail": .string(Self.text(error))]])]
            publish()
            throw error
        }
    }

    /// `_acpmux/models`: every harness's probed models, with their efforts.
    func models() async throws -> JSONValue {
        try await call(.models)
    }

    /// `_acpmux/harnesses` as the daemon answers it (the Chief editor's backend list).
    func harnessList() async throws -> JSONValue {
        try await call(.list)
    }

    // MARK: Watching

    /// Settings shows the list: follow `_acpmux/harnesses_changed` until the last watcher leaves.
    func beginWatching() {
        watchers += 1
        guard watchers == 1, let environment = environment() else { return }
        watch = environment.watchHarnesses { [weak self] in
            Task { @MainActor in await self?.refresh() }
        }
    }

    func endWatching() {
        watchers = max(0, watchers - 1)
        guard watchers == 0 else { return }
        watch?.cancel()
        watch = nil
    }

    // MARK: Plumbing

    private func manage(_ method: AcpmuxHarnessMethod, _ params: [String: any Sendable]) async throws -> JSONValue {
        do {
            return try await call(method, params)
        } catch let error as AcpmuxRPCError where error.isMethodMissing {
            manages = false
            publish()
            throw AgentHarnessFailure.unsupported
        }
    }

    /// The ids of the daemon's harnesses (`_acpmux/harnesses`), as Settings > Agents lists them.
    func listed() async throws -> [String] {
        try await call(.list)["harnesses"]?.objectValue.map { Array($0.keys) } ?? []
    }

    /// The Chief card's check of a new harness (one real hello turn through `_acpmux/harness/doctor`):
    /// whether a Chief turn can run on `id`. See ``chiefCheckPassed(_:profile:)``.
    func chiefCheck(id: String) async -> Bool {
        guard let report = try? await doctor(id: id) else { return false }
        let profile = (try? await call(.list))?["harnesses"]?[id]
        return Self.chiefCheckPassed(report, profile: profile)
    }

    /// Whether a doctor `report` lets a Chief switch to the harness. The doctor speaks ACP to the
    /// profile's own command; Codex's `codex app-server` speaks its own protocol, which acpmux runs
    /// through its in-process bridge, so the doctor failed Codex every time ("unknown variant
    /// `session/new`", reason `harness_protocol_mismatch`) and the card reverted every switch to
    /// Codex. That one failure leaves the verdict to acpmux's own probe of the harness (the
    /// catalog `profile`): no `probeError` and not `unavailable` passes.
    nonisolated static func chiefCheckPassed(_ report: JSONValue, profile: JSONValue?) -> Bool {
        if report["ok"]?.boolValue == true { return true }
        let failed = (report["steps"]?.arrayValue ?? []).filter { $0["ok"]?.boolValue == false }
        guard failed.count == 1, failed[0]["reason"]?.stringValue == "harness_protocol_mismatch",
              let profile else { return false }
        let set = { (key: String) in profile[key].map { $0 != .null && $0 != .bool(false) } ?? false }
        return !set("probeError") && !set("unavailable")
    }

    /// The daemon's harnesses a Chief's own turns can run on, for the Chief Settings picker. Not
    /// offered: the Chief harness (family `chief`, the person's chat with a Chief), terminal-only
    /// harnesses and ones acpmux marks unavailable, which the brain refuses (`harness_gate`);
    /// `cloud-v2`, which carries chats to cmux Cloud rather than running a model; another harness
    /// whose probe failed (not signed in: `gemini`, `openrouter`), while an official engine stays so
    /// its sign-in hint shows; and a second name for one launch: acpmux keeps `codex-acp` and
    /// `codex-app-server` as aliases of the `codex` bridge, and `github-copilot` and `openrouter`
    /// are opencode with a default model, which OpenCode's Model picker already offers.
    func chiefEngines() async throws -> [String] {
        Self.chiefEngines(in: try await call(.list)["harnesses"]?.objectValue ?? [:])
    }

    /// Families that are not a model a Chief turn runs on.
    nonisolated static let notChiefEngines: Set<String> = ["chief", "cloud-v2"]

    /// ``chiefEngines()`` over one `_acpmux/harnesses` `harnesses` object, sorted by id. Of profiles
    /// that launch the same command (kind, argv and env), the official engine's id is kept, else
    /// the shortest id.
    nonisolated static func chiefEngines(in harnesses: [String: JSONValue]) -> [String] {
        let official = Set(ChiefBackend.official.map(\.id))
        let runnable = harnesses.filter { id, profile in
            let set = { (key: String) in profile[key].map { $0 != .null && $0 != .bool(false) } ?? false }
            let family = profile["family"]?.stringValue ?? id
            return !notChiefEngines.contains(family) && !notChiefEngines.contains(id)
                && profile["kind"]?.stringValue != "terminal" && !set("unavailable")
                && (official.contains(id) || !set("probeError"))
        }
        // What a profile launches; nil (never an alias) when the daemon did not send its argv.
        func launch(_ profile: JSONValue) -> JSONValue? {
            guard let argv = profile["argv"], argv.arrayValue?.isEmpty == false else { return nil }
            return .array([profile["kind"] ?? .null, argv, profile["env"] ?? .null])
        }
        // The canonical name first: an official engine, then the shortest id, then by id.
        let ordered = runnable.keys.sorted { a, b in
            let rank = { (id: String) in (official.contains(id) ? 0 : 1, id.count) }
            return rank(a) != rank(b) ? rank(a) < rank(b) : a < b
        }
        var launches: [JSONValue] = []
        var kept: [String] = []
        for id in ordered {
            if let target = runnable[id].flatMap(launch) {
                if launches.contains(target) { continue }
                launches.append(target)
            }
            kept.append(id)
        }
        return kept.sorted()
    }

    /// `_acpmux/harness/health` (cx-ny85): the daemon's last check of every harness.
    func health() async throws -> [JSONValue] {
        try await call(.health)["harnesses"]?.arrayValue ?? []
    }

    private func call(_ method: AcpmuxHarnessMethod, _ params: [String: any Sendable] = [:]) async throws -> JSONValue {
        guard let environment = environment() else { throw AgentHarnessFailure.noDaemon }
        do {
            return try JSONValue.parse(try await environment.harness(method, params: params))
        } catch let error as AcpmuxRPCError where error.isUnreachable {
            throw AgentHarnessFailure.noDaemon
        }
    }

    private func publish() {
        var state: [String: JSONValue] = [
            "status": .string(status),
            "manages": .bool(manages),
            "harnesses": .array(AgentHarnessRows(list).rows),
            "doctor": .object(doctors),
        ]
        if let message { state["message"] = .string(message) }
        if let registry { state["registry"] = registry }
        if let removed { state["removed"] = removed }
        pageState = .object(state)
    }

    static func text(_ error: any Error) -> String {
        (error as? AgentHarnessFailure)?.message ?? (error as? AcpmuxRPCError)?.message
            ?? (error as? ActionFailure)?.message ?? error.localizedDescription
    }
}

nonisolated enum AgentHarnessFailure: Error, Equatable {
    /// No local acpmux (a mock agent host, or no binary).
    case noDaemon
    /// The daemon predates the harness operations.
    case unsupported

    var message: String {
        switch self {
        case .noDaemon: AgentHarnessStrings.noDaemon
        case .unsupported: AgentHarnessStrings.unsupported
        }
    }
}
