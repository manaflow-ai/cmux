public import CmuxNextPages
public import CmuxNextSettings
public import Foundation

/// Settings > Accounts > Billing (Labs `labs.billingUsage`): the plan and this period's usage meters,
/// the bundled `cmux --json billing usage` answer passed through (cmux-tui `cli/billing_usage.rs`
/// reads `cloud.plan.get`, `cloud.usage.current` and `cloud.machine.list` and works out every meter).
/// This type only relays; it computes nothing.
///
/// The switch off, no bundled CLI, or a failed run is one refusal, which the page draws as "couldn't
/// load" with Retry. It reads only on the page's ask (mount and Retry); it never polls.
///
/// Leo, 2026-12-01: "and billing in teh settings page. and usage meters. [...] we need to at least
/// put that first pass in".
@MainActor
public final class SettingsBillingUsage: PageProvider {
    public static let summaryOp = "cmux.settings.billing.summary"

    private let cli: @MainActor () async -> URL?
    private let enabled: @MainActor () -> Bool
    private let runCLI: @Sendable (URL, [String]) async throws -> (Int32, Data, Data)

    /// `enabled`: the Labs switch is on. `runCLI` is the bundled CLI's runner (a fake in tests).
    public init(cli: @escaping @MainActor () async -> URL?, enabled: @escaping @MainActor () -> Bool,
                runCLI: @escaping @Sendable (URL, [String]) async throws -> (Int32, Data, Data) = SettingsAgentIntegrations.run) {
        self.cli = cli
        self.enabled = enabled
        self.runCLI = runCLI
    }

    public func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        guard op == Self.summaryOp else { throw PageError.unknownOp(op) }
        guard enabled() else { throw Self.unavailable("the Billing switch is off") }
        guard let cli = await cli() else { throw Self.unavailable("no bundled cmux CLI") }
        let reply = try? await runCLI(cli, ["--json", "billing", "usage"])
        guard let reply, reply.0 == 0, let summary = SettingsIntegrationsHub.lastLine(reply.1),
              summary["plan_id"] != nil else {
            let failure = reply.flatMap { SettingsIntegrationsHub.lastLine($0.1) ?? SettingsIntegrationsHub.lastLine($0.2) }
            throw PageError(code: failure?["error"]?["code"]?.stringValue ?? "cmux.page.unavailable",
                            message: failure?["error"]?["message"]?.stringValue ?? "billing usage did not answer")
        }
        return summary
    }

    static func unavailable(_ why: String) -> PageError {
        PageError(code: "cmux.page.unavailable", message: why)
    }
}
