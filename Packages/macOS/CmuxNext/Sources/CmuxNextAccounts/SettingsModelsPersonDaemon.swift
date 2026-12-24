import CmuxNextAgentPane
import CmuxNextPages
import Foundation

/// Calls a sign-in or token-capture RPC over the proved-person unix line (`AcpmuxPersonLine`),
/// mirroring `SettingsModels.callChatGPTDevice`. Under `override` (tests), routes through the
/// injected test daemon closure instead.
enum SettingsModelsPersonDaemon {
    @MainActor
    static func call(
        _ environment: AcpmuxEnvironment,
        _ method: AcpmuxHarnessMethod,
        _ params: [String: any Sendable],
        deadline: Duration,
        override: (() async throws -> Data)? = nil
    ) async throws -> JSONValue {
        if let override { return try JSONValue.parse(try await override()) }
        guard let line = await AcpmuxPersonLine.open(environment, deadline: deadline) else {
            throw PageError.unavailable("cannot reach the local acpmux")
        }
        defer { line.close() }
        guard line.isPerson else { throw PageError.unavailable("Sign-in is unavailable") }
        guard let reply = await line.call(method.rawValue, params) else {
            if let reason = line.lastErrorReason, !reason.isEmpty {
                throw PageError(code: "cmux.models.\(reason)", message: line.lastError ?? "Sign-in did not complete")
            }
            if let message = line.lastError, !message.isEmpty {
                throw PageError(code: "cmux.models.failed", message: message)
            }
            throw PageError.unavailable("the local acpmux did not answer")
        }
        guard let value = JSONValue(foundation: reply) else {
            throw PageError.invalidParams("invalid sign-in reply")
        }
        return value
    }
}
