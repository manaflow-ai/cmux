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
/// `cmux.settings.cloud.allotment.get` and `.set`), answered here so the app target only routes the op.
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
/// the Cloud app server's `cloud.allotment.get` answer passed through, and its `cloud.allotment.set`
/// (only the team's hold for its people; the server checks the args and refuses everything else).
///
/// The switch off, signed out, or any failure of the read (allotments are off for the team:
/// `cmux.cloud.allotment_off`) is one refusal; the page reads it as no view and draws the card's
/// unavailable line. A refused set keeps the server's own sentence (``refusedCode``), which the
/// card shows under the control.
@MainActor
public struct CloudAllotmentPage {
    /// `cloud.allotment.set` with the page's params as JSON args; its answer as JSON.
    public typealias Write = @MainActor (_ args: Data) async throws -> Data

    private let available: @MainActor () -> Bool
    private let get: @MainActor () async throws -> Data
    private let set: Write?

    /// `available`: the Labs switch is on and the person is signed in to Cloud. `get`:
    /// `cloud.allotment.get`'s answer as JSON. `set`: `cloud.allotment.set`; nil serves only the read.
    public init(available: @escaping @MainActor () -> Bool, get: @escaping @MainActor () async throws -> Data,
                set: Write? = nil) {
        self.available = available
        self.get = get
        self.set = set
    }

    /// One closure for both ops, as the App wires it: `ops(op, args as JSON, person)` is the Cloud app
    /// op's answer as JSON (`null` when the app's Cloud went away). The read sends no args and is no
    /// person's act; the set carries the page's params and is the person's own.
    public init(available: @escaping @MainActor () -> Bool,
                ops: @escaping @MainActor (_ op: String, _ args: Data, _ person: Bool) async throws -> Data) {
        self.init(available: available, get: { try await ops("cloud.allotment.get", Data("{}".utf8), false) },
                  set: { try await ops("cloud.allotment.set", $0, true) })
    }

    /// The page's two ops by name: `cmux.settings.cloud.allotment.get`, and `.set`, which first runs
    /// `person` (it throws unless the person's own click or key backs the call).
    @MainActor public func call(_ op: String, _ params: JSONValue, person: @MainActor () throws -> Void) async throws -> JSONValue {
        guard op.hasSuffix(".set") else { return try await read() }
        try person()
        return try await write(params)
    }

    /// `cmux.settings.cloud.allotment.get`.
    public func read() async throws -> JSONValue {
        guard available() else { throw Self.unavailable }
        // A null answer (the app's Cloud went away mid-read) is no view either.
        guard let view = try? JSONValue.parse(await get()), view != .null else { throw Self.unavailable }
        return view
    }

    /// `cmux.settings.cloud.allotment.set`: the page's params passed through as the op's args (the
    /// server checks them); its answer passed back.
    public func write(_ params: JSONValue) async throws -> JSONValue {
        guard available(), let set else { throw Self.unavailable }
        do {
            // A null answer (the app's Cloud went away mid-write) changed nothing.
            let answer = try JSONValue.parse(await set(JSONEncoder().encode(params)))
            guard answer != .null else { throw Self.unavailable }
            return answer
        } catch let failure as CloudAppOpFailure {
            throw PageError(code: Self.refusedCode, message: failure.description, retryable: failure.retryable,
                            details: .object(["code": .string(failure.code)]))
        }
    }

    static let unavailable = PageError(code: "cmux.page.unavailable", message: "team compute is unavailable")
    /// A set the Cloud app server refused: `message` is the server's sentence for the person, `details.code` its code.
    public static let refusedCode = "cmux.settings.cloud.allotment.refused"
}
