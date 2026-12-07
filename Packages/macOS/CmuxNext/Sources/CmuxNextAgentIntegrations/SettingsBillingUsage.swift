public import CmuxNextPages
public import CmuxNextSettings
public import Foundation

/// Settings > Accounts > Billing (on for everyone): the plan and this period's usage meters,
/// the bundled `cmux --json billing usage` answer passed through (cmux-tui `cli/billing_usage.rs`
/// reads `cloud.plan.get`, `cloud.usage.current` and `cloud.machine.list` and works out every meter).
/// This type only relays; it computes nothing, except that the plan's name is the app's one product-name
/// mapping (`planName`, the app passes `BillingStrings.planName`), so the page says "cmux NEXT Pro" as every
/// other billing surface does. Every number is the server's.
///
/// `account_usage` rides along: the Cloud control plane's `GET /v1/account/usage` answer as it is (the included
/// models' quotas, the credit balance, the data tier's switch state, the packs), which the page's Inference &
/// Credits rows draw. The app reads none of its fields, so the server changes them with no app release. A read
/// that gave nothing leaves the field out and the card shows the rest.
///
/// No bundled CLI, or a failed run is one refusal, which the page draws as "couldn't
/// load" with Retry. It reads only on the page's ask (mount and Retry); it never polls.
///
/// Leo, 2026-12-01: "and billing in teh settings page. and usage meters. [...] we need to at least
/// put that first pass in".
@MainActor
public final class SettingsBillingUsage: PageProvider {
    public static let summaryOp = "cmux.settings.billing.summary"

    private let cli: @MainActor () async -> URL?
    private let planName: @MainActor (String) -> String?
    private let accountUsage: @MainActor () async -> JSONValue?
    private let runCLI: @Sendable (URL, [String]) async throws -> (Int32, Data, Data)

    /// `planName`: a plan id's product name (nil: keep the CLI's). `accountUsage`: the control plane's account usage,
    /// nil when it could not be read. `runCLI` is the bundled CLI's runner (a fake in tests).
    public init(cli: @escaping @MainActor () async -> URL?, planName: @escaping @MainActor (String) -> String? = { _ in nil },
                accountUsage: @escaping @MainActor () async -> JSONValue? = SettingsBillingUsage.noAccountUsage,
                runCLI: @escaping @Sendable (URL, [String]) async throws -> (Int32, Data, Data) = SettingsAgentIntegrations.run) {
        self.cli = cli
        self.planName = planName
        self.accountUsage = accountUsage
        self.runCLI = runCLI
    }

    /// The default `accountUsage`: none read. A named function, not a `{ nil }` literal: an async closure default
    /// is emitted in every calling module and can link with the wrong context size (crash_ratchet.py, cx-bsue).
    public static func noAccountUsage() async -> JSONValue? { nil }

    public func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        guard op == Self.summaryOp else { throw PageError.unknownOp(op) }
        guard let cli = await cli() else { throw Self.unavailable("no bundled cmux CLI") }
        // Both reads start together: the card waits for the slower one, not their sum.
        let readUsage = accountUsage
        async let usage = readUsage()
        let reply = try? await runCLI(cli, ["--json", "billing", "usage"])
        guard let reply, reply.0 == 0, let summary = SettingsIntegrationsHub.lastLine(reply.1),
              summary["plan_id"] != nil else {
            let failure = reply.flatMap { SettingsIntegrationsHub.lastLine($0.1) ?? SettingsIntegrationsHub.lastLine($0.2) }
            throw PageError(code: failure?["error"]?["code"]?.stringValue ?? "cmux.page.unavailable",
                            message: failure?["error"]?["message"]?.stringValue ?? "billing usage did not answer")
        }
        return Self.with(accountUsage: await usage, in: Self.named(summary, planName))
    }

    /// The summary with `account_usage` when the control plane answered one (an object); otherwise as it is.
    static func with(accountUsage usage: JSONValue?, in summary: JSONValue) -> JSONValue {
        guard case .object(var fields) = summary, let usage, usage.objectValue != nil else { return summary }
        fields["account_usage"] = usage
        return .object(fields)
    }

    /// The summary with `plan_name` from `planName` when the account has a plan.
    static func named(_ summary: JSONValue, _ planName: (String) -> String?) -> JSONValue {
        guard case .object(var fields) = summary, fields["has_plan"]?.boolValue == true,
              let id = fields["plan_id"]?.stringValue, let name = planName(id) else { return summary }
        fields["plan_name"] = .string(name)
        return .object(fields)
    }

    static func unavailable(_ why: String) -> PageError {
        PageError(code: "cmux.page.unavailable", message: why)
    }
}
