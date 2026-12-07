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

/// Settings > Cloud > Compute (Labs `labs.teamCompute`): the team's allotment as the platform sends it,
/// the Cloud app server's `cloud.allotment.get` answer passed through. Only the read is served, so the
/// card is read-only.
///
/// The switch off, signed out, or any failure (allotments are off for the team:
/// `cmux.cloud.allotment_off`) is one refusal; the page reads it as no view and draws the card's
/// unavailable line.
@MainActor
public struct CloudAllotmentPage {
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

    static let unavailable = PageError(code: "cmux.page.unavailable", message: "team compute is unavailable")
}
