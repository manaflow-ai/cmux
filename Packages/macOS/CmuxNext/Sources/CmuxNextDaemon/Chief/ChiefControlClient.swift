public import Foundation

/// Result of an explicit Chief turn action. A refused action is still a valid
/// response (`retried`/`continued` is false); `reason` lets the caller keep a
/// Continue affordance while a stopped turn finishes cancelling.
public struct ChiefTurnActionResult: Decodable, Sendable, Equatable {
    public var continued: Bool?
    public var retried: Bool?
    public var reason: String?
}

/// Why a Chief control op failed, one case per thing the user can be told.
public enum ChiefControlError: Error, Sendable, Equatable {
    /// No connection to the daemon in front of the brain, or the daemon
    /// could not reach the brain (`operation.failed` reason `unavailable`).
    case unreachable
    /// The daemon refused this connection (`origin.forbidden`).
    case forbidden
    /// The daemon has no brain tools socket (reason `not_configured`).
    case notConfigured
    /// The daemon does not know the operation (an older cmux-tui).
    case unsupported
    /// The brain refused (reason `unknown_harness`, `invalid_effort`, ...).
    case refused(reason: String, message: String)
    case other(String)

    /// Rust's `chief_brain.control_error` names the case.
    public init(_ error: any Error) {
        let wire: ChiefControlRules.ErrorWire = ChiefControlRules.call(
            "control_error", ChiefControlRules.DaemonErrorWire(error),
            fallback: .init(kind: "other", message: String(describing: error)))
        self.init(kind: wire.kind, reason: wire.reason, message: wire.message)
    }

    /// The case a rules error wire (`{kind, reason?, message?}`) names; an unknown kind is `other`.
    public init(kind: String, reason: String?, message: String?) {
        switch kind {
        case "unreachable": self = .unreachable
        case "forbidden": self = .forbidden
        case "notConfigured": self = .notConfigured
        case "unsupported": self = .unsupported
        case "refused": self = .refused(reason: reason ?? "", message: message ?? "")
        default: self = .other(message ?? "")
        }
    }

    /// The error as the rules name it: `kind`, and `reason` / `message` where the case has them.
    public var wire: (kind: String, reason: String?, message: String?) {
        switch self {
        case .unreachable: ("unreachable", nil, nil)
        case .forbidden: ("forbidden", nil, nil)
        case .notConfigured: ("notConfigured", nil, nil)
        case .unsupported: ("unsupported", nil, nil)
        case .refused(let reason, let message): ("refused", reason, message)
        case .other(let message): ("other", nil, message)
        }
    }
}

/// `chief.engine.get` / `chief.engine.set` / `chief.stop` /
/// `chief.automation.list|update` on one daemon connection. Its own type,
/// not a `DaemonConnection` extension (that type's line budget is frozen).
public struct ChiefControlClient: Sendable {
    public let connection: DaemonConnection

    public init(_ connection: DaemonConnection) {
        self.connection = connection
    }

    /// `chief.engine.get`: the brain's engine report. `chief` names a Chief
    /// that is not the default (chief-brains-v1); nil: the default Chief.
    public func chiefEngine(chief: String? = nil) async throws(ChiefControlError) -> ChiefEngineReport {
        do {
            return try await connection.resourceRequest({ id in
                ResourceRequestEnvelope(id: id, operation: "chief.engine.get", params: Self.naming(chief, [:]))
            }, as: ChiefEngineReport.self)
        } catch {
            throw ChiefControlError(error)
        }
    }

    /// `chief.engine.set`: absent fields stay, "default" clears one; the
    /// report after the write. `chief` as in `chiefEngine(chief:)`.
    public func setChiefEngine(harness: String? = nil, model: String? = nil, effort: String? = nil,
                               speed: String? = nil, chief: String? = nil) async throws(ChiefControlError) -> ChiefEngineReport {
        let fields = [("harness", harness), ("model", model), ("effort", effort), ("speed", speed)]
        return try await setChiefEngine(Dictionary(uniqueKeysWithValues: fields.compactMap { key, value in value.map { (key, $0) } }), chief: chief)
    }

    /// The fields `chief.engine.set` takes: the turns' engine, and the reaction classifier (a416).
    /// `computer` is the Cloud machine the Chief does computer use on (`machine:<id>`, cmux issue 36047).
    /// Rust's `chief_brain.engine_set_keys`.
    public static let engineSetKeys: Set<String> = {
        struct Reply: Decodable { var keys: [String] }
        let empty: [String: String] = [:]
        return Set(ChiefControlRules.call("engine_set_keys", empty, fallback: Reply(keys: [])).keys)
    }()

    /// Old FFI pins must not turn a picker write into a successful empty mutation.
    public static var supportsCompactor: Bool {
        engineSetKeys.isSuperset(of: ["compactor_harness", "compactor_model", "compactor_speed"])
    }

    /// `params` of a `chief.engine.set` of `fields` (only ``engineSetKeys``; "default" clears one):
    /// Rust's `chief_brain.engine_set_params`.
    static func engineSetParams(_ fields: [String: String], chief: String?) -> [String: JSONValue] {
        struct Request: Encodable { var fields: [String: String]; var chief: String? }
        struct Reply: Decodable { var params: [String: JSONValue] }
        return ChiefControlRules.call("engine_set_params", Request(fields: fields, chief: chief),
                                      fallback: Reply(params: naming(chief, [:]))).params
    }

    /// `chief.engine.set` of any ``engineSetKeys`` fields: absent ones stay, "default" clears one.
    public func setChiefEngine(_ fields: [String: String], chief: String? = nil) async throws(ChiefControlError) -> ChiefEngineReport {
        let params = Self.engineSetParams(fields, chief: chief)
        let key = "cmux-next-chief-engine-" + UUID().uuidString.lowercased()
        do {
            return try await connection.resourceRequest({ id in
                ResourceRequestEnvelope(id: id, operation: "chief.engine.set", params: params, idempotencyKey: key)
            }, as: ResourceMutationResult<ChiefEngineReport>.self).value
        } catch {
            throw ChiefControlError(error)
        }
    }

    /// `chief.stop`: true when a running turn was stopped. `chief` as in
    /// `chiefEngine(chief:)`.
    public func stopChief(chief: String? = nil) async throws(ChiefControlError) -> Bool {
        struct Stopped: Decodable, Sendable { var stopped: Bool }
        let key = "cmux-next-chief-stop-" + UUID().uuidString.lowercased()
        let params = Self.naming(chief, [:])
        do {
            return try await connection.resourceRequest({ id in
                ResourceRequestEnvelope(id: id, operation: "chief.stop", params: params, idempotencyKey: key)
            }, as: ResourceMutationResult<Stopped>.self).value.stopped
        } catch {
            throw ChiefControlError(error)
        }
    }

    /// `chief.continue`: resume the message batch closed by the owner's last
    /// stop. The brain returns false when there is no stopped batch or while
    /// cancellation is still settling.
    public func continueChief(chief: String? = nil) async throws(ChiefControlError) -> ChiefTurnActionResult {
        let key = "cmux-next-chief-continue-" + UUID().uuidString.lowercased()
        do {
            return try await connection.resourceRequest({ id in
                ResourceRequestEnvelope(id: id, operation: "chief.continue", params: Self.naming(chief, [:]), idempotencyKey: key)
            }, as: ResourceMutationResult<ChiefTurnActionResult>.self).value
        } catch {
            throw ChiefControlError(error)
        }
    }

    /// `chief.retry {message}`: re-answer one committed person message in a
    /// Chief conversation. A running turn is reported as `busy`.
    public func retryChief(message: String, chief: String? = nil) async throws(ChiefControlError) -> ChiefTurnActionResult {
        let key = "cmux-next-chief-retry-" + UUID().uuidString.lowercased()
        let params = Self.naming(chief, ["message": .string(message)])
        do {
            return try await connection.resourceRequest({ id in
                ResourceRequestEnvelope(id: id, operation: "chief.retry", params: params, idempotencyKey: key)
            }, as: ResourceMutationResult<ChiefTurnActionResult>.self).value
        } catch {
            throw ChiefControlError(error)
        }
    }

    /// `chief.stop {all: true}` (Stop all agents): the running turn and every
    /// subagent at work or queued stop; the answer names the subagents (the
    /// undo toast's list and its Restart). `chief` as in `chiefEngine(chief:)`.
    public func stopAllAgents(chief: String? = nil) async throws(ChiefControlError) -> ChiefStopAll {
        let key = "cmux-next-chief-stop-all-" + UUID().uuidString.lowercased()
        let params = Self.naming(chief, ["all": .bool(true)])
        do {
            return try await connection.resourceRequest({ id in
                ResourceRequestEnvelope(id: id, operation: "chief.stop", params: params, idempotencyKey: key)
            }, as: ResourceMutationResult<ChiefStopAll>.self).value
        } catch {
            throw ChiefControlError(error)
        }
    }

    /// `chief.stop {restart: [ids]}` (Restart on the stop-all toast): those
    /// subagents go on; nothing stops. `chief` as in `chiefEngine(chief:)`.
    public func restartAgents(_ names: [String], chief: String? = nil) async throws(ChiefControlError) -> ChiefRestart {
        let key = "cmux-next-chief-restart-" + UUID().uuidString.lowercased()
        let params = Self.naming(chief, ["restart": .array(names.map(JSONValue.string))])
        do {
            return try await connection.resourceRequest({ id in
                ResourceRequestEnvelope(id: id, operation: "chief.stop", params: params, idempotencyKey: key)
            }, as: ResourceMutationResult<ChiefRestart>.self).value
        } catch {
            throw ChiefControlError(error)
        }
    }

    /// `chief.automation.list`: the Chief's automations, oldest first (issue 25573). `chief` as
    /// in `chiefEngine(chief:)`.
    public func chiefAutomations(chief: String? = nil) async throws(ChiefControlError) -> [ChiefAutomation] {
        do {
            return try await connection.resourceRequest({ id in
                ResourceRequestEnvelope(id: id, operation: "chief.automation.list", params: Self.naming(chief, [:]))
            }, as: ChiefAutomationList.self).automations
        } catch {
            throw ChiefControlError(error)
        }
    }

    /// `chief.automation.update`: pauses, resumes, deletes or runs automation `id` now; the
    /// list after the change. `chief` as in `chiefEngine(chief:)`.
    public func updateChiefAutomation(_ id: String, _ action: ChiefAutomationAction,
                                      chief: String? = nil) async throws(ChiefControlError) -> [ChiefAutomation] {
        let key = "cmux-next-chief-automation-" + UUID().uuidString.lowercased()
        let params = Self.naming(chief, ["automation": .string(id), "action": .string(action.rawValue)])
        do {
            return try await connection.resourceRequest({ id in
                ResourceRequestEnvelope(id: id, operation: "chief.automation.update", params: params, idempotencyKey: key)
            }, as: ResourceMutationResult<ChiefAutomationList>.self).value.automations
        } catch {
            throw ChiefControlError(error)
        }
    }

    /// `chief.stop {start: name}` (Start now on a queued agent in Home): that
    /// queued subagent starts at once, past the live cap; nothing stops.
    /// `chief` as in `chiefEngine(chief:)`. A brain that refuses (the agent
    /// is not queued) throws.
    public func startAgent(_ name: String, chief: String? = nil) async throws(ChiefControlError) -> ChiefStartNow {
        let key = "cmux-next-chief-start-" + UUID().uuidString.lowercased()
        let params = Self.naming(chief, ["start": .string(name)])
        do {
            return try await connection.resourceRequest({ id in
                ResourceRequestEnvelope(id: id, operation: "chief.stop", params: params, idempotencyKey: key)
            }, as: ResourceMutationResult<ChiefStartNow>.self).value
        } catch {
            throw ChiefControlError(error)
        }
    }

    /// `params` with the `chief` field when `chief` names a Chief.
    static func naming(_ chief: String?, _ params: [String: JSONValue]) -> [String: JSONValue] {
        guard let chief, !chief.isEmpty else { return params }
        return params.merging(["chief": .string(chief)]) { _, named in named }
    }
}
