public import CmuxNextAgentPane
public import CmuxNextPages
public import CmuxNextSettings
public import Foundation

/// Settings > Usage: every Claude and Codex account's plan limits (5-hour, weekly, ...), as acpmux's
/// `_acpmux/accounts/usage` answers them (acpmux `server/accounts/usage.rs` reads and shapes every
/// window; this type only relays). Read when the page asks (open, Refresh, window focus), never on a timer.
///
/// An older daemon without the method, or no daemon at all, answers `{accounts: [], unavailable: true}`
/// so the card shows its empty state instead of an error. Any other refusal is the page's error (Retry).
///
/// Leo, 2026-12-10: "the bottom left i wanted the usage as an option, and usage data in settings."
@MainActor
public final class SettingsAccountsUsage: PageProvider {
    public static let summaryOp = "cmux.settings.usage.summary"

    private let read: @MainActor () async throws -> Data

    /// `read`: one `_acpmux/accounts/usage` call (a fake in tests).
    public init(read: @escaping @MainActor () async throws -> Data) {
        self.read = read
    }

    /// The page's part, asking the daemon `environment` names (nil: no daemon, the empty state).
    public static func live(environment: @escaping @MainActor () async -> AcpmuxEnvironment?) -> SettingsAccountsUsage {
        SettingsAccountsUsage {
            guard let environment = await environment() else {
                throw AcpmuxRPCError(name: "acpmux.unreachable", message: "no acpmux")
            }
            return try await environment.harness(.accountsUsage, params: [:])
        }
    }

    public func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        guard op == Self.summaryOp else { throw PageError.unknownOp(op) }
        let data: Data
        do {
            data = try await read()
        } catch let error as AcpmuxRPCError where error.isMethodMissing || error.isUnreachable {
            return Self.unavailable
        } catch let error as AcpmuxRPCError {
            throw PageError(code: "cmux.usage.failed", message: error.message)
        } catch {
            throw PageError(code: "cmux.usage.failed", message: String(describing: error))
        }
        guard let reply = try? JSONValue.parse(data), reply["accounts"]?.arrayValue != nil else {
            throw PageError(code: "cmux.usage.failed", message: "unexpected _acpmux/accounts/usage reply")
        }
        return reply
    }

    /// The answer when this daemon has no accounts usage (older acpmux) or none runs.
    static let unavailable: JSONValue = ["accounts": .array([]), "unavailable": true]
}
