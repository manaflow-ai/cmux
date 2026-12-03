@testable import CmuxNextAgentIntegrations
import CmuxNextPages
import CmuxNextSettings
import Foundation
import Testing

/// Settings > Accounts > Billing names the plan with the app's one product-name mapping (the app passes
/// `BillingStrings.planName`), not the CLI's short name, and passes every number through untouched.
@MainActor struct SettingsBillingUsageTests {
    nonisolated static let answer = #"{"plan_id":"next_pro","plan_name":"Pro","has_plan":true,"meters":[{"id":"machine_hours","limit":7}]}"#

    func provider(_ planName: @escaping @MainActor (String) -> String?) -> SettingsBillingUsage {
        SettingsBillingUsage(cli: { URL(fileURLWithPath: "/bin/true") }, planName: planName,
                             runCLI: { _, _ in (0, Data((Self.answer + "\n").utf8), Data()) })
    }

    @Test func thePlanTakesTheAppsProductName() async throws {
        let summary = try await provider { $0 == "next_pro" ? "cmux NEXT Pro" : nil }
            .call(SettingsBillingUsage.summaryOp, params: .null, context: PageCallContext(page: "cmux.settings"))
        #expect(summary["plan_name"]?.stringValue == "cmux NEXT Pro")
        #expect(summary["meters"] == JSONValue.array([.object(["id": .string("machine_hours"), "limit": .number(7)])]))
    }

    @Test func noPlanKeepsTheCLIsAnswer() {
        let none = JSONValue.object(["plan_id": .string("free"), "plan_name": .string("free"), "has_plan": .bool(false)])
        #expect(SettingsBillingUsage.named(none) { _ in "cmux NEXT Pro" } == none)
    }
}
