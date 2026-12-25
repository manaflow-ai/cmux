import CmuxNextAgentPane
import CmuxNextPages
import CmuxNextSettings
import Foundation

/// Calls a sign-in or token-capture RPC over the proved-person unix line (`AcpmuxPersonLine`),
/// mirroring `SettingsModels.callChatGPTDevice`. Under `models.hasDaemonOverride` (tests), routes
/// through `models.daemon`.
enum SettingsModelsPersonDaemon {
    @MainActor
    static func call(
        _ models: SettingsModels,
        _ environment: AcpmuxEnvironment,
        _ method: AcpmuxHarnessMethod,
        _ params: [String: any Sendable],
        deadline: Duration
    ) async throws -> JSONValue {
        if models.hasDaemonOverride {
            return try JSONValue.parse(try await models.daemon(environment, method, params))
        }
        guard let line = await AcpmuxPersonLine.open(environment, deadline: deadline) else {
            throw PageError.unavailable("cannot reach the local acpmux")
        }
        defer { line.close() }
        guard line.isPerson else { throw PageError.unavailable("Sign-in is unavailable") }
        guard let reply = await line.call(method.rawValue, params) else {
            throw rpcFailure(code: line.lastErrorCode, reason: line.lastErrorReason, message: line.lastError)
        }
        guard let value = JSONValue(foundation: reply) else {
            throw PageError.invalidParams("invalid sign-in reply")
        }
        return value
    }

    /// Maps an `AcpmuxPersonLine` refusal to the same `PageError` codes `SettingsModels.daemon`
    /// produces, preserving JSON-RPC `-32601` -> `cmux.models.unsupported` for older-daemon fallback.
    nonisolated static func rpcFailure(code: Int?, reason: String?, message: String?) -> PageError {
        if let reason, !reason.isEmpty {
            return PageError(code: "cmux.models.\(reason)", message: message ?? "Sign-in did not complete")
        }
        if code == -32601 {
            return PageError(code: "cmux.models.unsupported", message: message ?? "Method not found")
        }
        if let message, !message.isEmpty {
            return PageError(code: "cmux.models.failed", message: message)
        }
        return PageError.unavailable("the local acpmux did not answer")
    }
}
