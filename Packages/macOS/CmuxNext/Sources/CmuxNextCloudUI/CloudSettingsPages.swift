public import CmuxNextCloud
public import CmuxNextPages
public import CmuxNextSettings
public import Foundation

/// JSON payload for `cmux.settings.cloud.plan.get` (Settings > Cloud > Default Machine Size).
public struct CloudSettingsPlanPage {
    public init() {}
    public nonisolated static func json(_ limits: CloudMachineLimits?) -> JSONValue {
        guard let limits else { return .object(["plan_id": .null]) }
        let planId: JSONValue = limits.planId.map { JSONValue.string($0) } ?? .null
        let maxCpu: JSONValue = limits.vcpusByMemoryMb.values.max().map { JSONValue($0) } ?? .null
        let memory: [JSONValue] = limits.memoryOptionsMb.map { JSONValue($0) }
        let locked: [JSONValue] = (limits.lockedMemoryOptionsMb ?? []).map { JSONValue($0) }
        let fields: [String: JSONValue] = [
            "plan_id": planId,
            "max_cpu": maxCpu,
            "memory_options_mb": .array(memory),
            "locked_memory_options_mb": .array(locked),
        ]
        return .object(fields)
    }
}

/// What the Settings page's Cloud cards ask the app (`cmux.settings.environments.*`,
/// `cmux.settings.cloud.allotment.get`, `cmux.settings.cloud.spending.*`), answered here so the app target only routes the op.
extension CloudEnvironmentsSettings {
    /// `cmux.settings.environments.state`: the state is read here, encoded off the main actor.
    public func pageState() async -> JSONValue {
        await Self.pageValue(state) ?? .null
    }

    /// `cmux.settings.environments.run`: the params decode and the answer encodes off the main actor.
    public func runPage(_ params: JSONValue) async throws -> JSONValue {
        guard let run = await Self.runRequest(params) else {
            throw PageError.invalidParams("unknown environments action")
        }
        let result = await self.run(run)
        return await Self.pageValue(result) ?? .object([:])
    }

    @concurrent nonisolated private static func pageValue(_ value: some Encodable & Sendable) async -> JSONValue? {
        try? JSONValue.parse(JSONEncoder().encode(value))
    }

    @concurrent nonisolated private static func runRequest(_ params: JSONValue) async -> CloudEnvironmentsRun? {
        try? JSONDecoder().decode(CloudEnvironmentsRun.self, from: JSONSerialization.data(withJSONObject: params.foundationObject))
    }
}

/// Settings > Cloud > Compute (Labs `labs.teamCompute`): the team's allotment as the platform sends it,
/// the Cloud app server's `cloud.allotment.get` answer passed through. Only the read is served, so the
/// card is read-only.
///
/// The switch off, signed out, or any failure (allotments are off for the team:
/// `cmux.cloud.allotment_off`) is one refusal; the page reads it as no view and draws the card's
/// unavailable line.
@MainActor
public final class CloudAllotmentPage: CloudSettingsPart {
    public static let ops = ["cmux.settings.cloud.allotment.get"]
    private let available: @MainActor () -> Bool
    private let get: @MainActor () async throws -> Data

    /// `available`: the Labs switch is on and the person is signed in to Cloud. `get`:
    /// `cloud.allotment.get`'s answer as JSON.
    public init(available: @escaping @MainActor () -> Bool, get: @escaping @MainActor () async throws -> Data) {
        self.available = available
        self.get = get
    }

    /// `cmux.settings.cloud.allotment.get`.
    public func read() async throws -> JSONValue {
        guard available() else { throw Self.unavailable }
        // A null answer (the app's Cloud went away mid-read) is no view either.
        guard let view = try? JSONValue.parse(await get()), view != .null else { throw Self.unavailable }
        return view
    }

    public func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        guard op == "cmux.settings.cloud.allotment.get" else { throw PageError.unknownOp(op) }
        return try await read()
    }

    static let unavailable = PageError(code: "cmux.page.unavailable", message: "team compute is unavailable")
}

/// Settings → Cloud → Spending (RFD 0080 "Spend controls"), behind `cmux.cloud.spendingWrite` (default off:
/// `defaults write … cmux.cloud.spendingWrite -bool YES`). Off or signed out, both ops refuse and the card draws
/// nothing. The save is the person's own: the app posts `usage.cap.set` with their session; Rust words the answer.
@MainActor
public final class CloudSpendingPage: CloudSettingsPart {
    /// The defaults key of the switch; nothing sets it.
    public static let flag = "cmux.cloud.spendingWrite"
    public static let ops = ["cmux.settings.cloud.spending.state", "cmux.settings.cloud.spending.set"]
    private let available: @MainActor () -> Bool
    private let save: @MainActor (_ overageUsd: Double?, _ key: String) async -> Data

    /// `signedIn`: the person is signed in to Cloud (the page adds the ``flag`` switch). `save`: the outcome's JSON
    /// (`CloudSpendingWrite`).
    public init(signedIn: @escaping @MainActor () -> Bool, save: @escaping @MainActor (_ overageUsd: Double?, _ key: String) async -> Data) {
        self.available = { UserDefaults.standard.bool(forKey: Self.flag) && signedIn() }
        self.save = save
    }

    public func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        switch op {
        case "cmux.settings.cloud.spending.state": return try state()
        case "cmux.settings.cloud.spending.set": return try await set(params, context: context)
        default: throw PageError.unknownOp(op)
        }
    }

    /// `cmux.settings.cloud.spending.state`: `{available: true}`, or the refusal the card reads as nothing to draw.
    public func state() throws -> JSONValue {
        guard available() else { throw Self.unavailable }
        return ["available": .bool(true)]
    }

    /// `cmux.settings.cloud.spending.set {overage_usd, key}`, on the person's own gesture: the outcome
    /// (`{kind: saved|invalid|refused, …}`).
    public func set(_ params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        guard available() else { throw Self.unavailable }
        guard context.userGesture || context.isConfirmedUser else {
            throw PageError(code: PageNativeOp.userOnlyCode, message: "the overage limit changes only on the person's own click")
        }
        guard let key = params["key"]?.stringValue, !key.isEmpty else { throw PageError.invalidParams("key is required") }
        let usd: Double?
        switch params["overage_usd"] {
        case nil, .null?: usd = nil
        case let value?:
            guard let number = value.doubleValue else { throw PageError.invalidParams("overage_usd is a number or null") }
            usd = number
        }
        return (try? JSONValue.parse(await save(usd, key))) ?? ["kind": "refused", "code": "unknown", "retry": false]
    }

    static let unavailable = PageError(code: "cmux.page.unavailable", message: "spending is unavailable")
}

/// A Cloud settings page that answers its own ``ops`` through the Settings provider's `parts`, so the app target
/// registers it in one line and keeps no per-op case.
@MainActor
public protocol CloudSettingsPart: PageProvider {
    static var ops: [String] { get }
}

extension CloudSettingsPart {
    /// Answers each of ``ops`` in `parts` (the Settings provider's per-op registry).
    public func register(in parts: inout [String: any PageProvider]) {
        Self.ops.forEach { parts[$0] = self }
    }
}
