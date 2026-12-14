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

    /// `account_usage` is the control plane's answer as it is, fields the app does not know included.
    @Test func accountUsageRidesAlongUntouched() async throws {
        let usage: JSONValue = ["version": "v9", "bars": [["kind": "inference_zdr", "used": 1.5, "limit": 8]], "later_field": ["x": 1]]
        let billing = SettingsBillingUsage(cli: { URL(fileURLWithPath: "/bin/true") }, accountUsage: { usage },
                                           runCLI: { _, _ in (0, Data((Self.answer + "\n").utf8), Data()) })
        let summary = try await billing.call(SettingsBillingUsage.summaryOp, params: .null, context: PageCallContext(page: "cmux.settings"))
        #expect(summary["account_usage"] == usage)
        #expect(summary["plan_id"]?.stringValue == "next_pro")
    }

    /// A read that gave nothing (signed out, an older backend, a failure) leaves the field out; the card still shows.
    @Test func aMissingAccountUsageLeavesTheFieldOut() async throws {
        let summary = try await provider { _ in nil }
            .call(SettingsBillingUsage.summaryOp, params: .null, context: PageCallContext(page: "cmux.settings"))
        #expect(summary["plan_id"]?.stringValue == "next_pro")
        #expect(summary.objectValue?.keys.contains("account_usage") == false)
        let plain = JSONValue.object(["plan_id": "next_pro"])
        #expect(SettingsBillingUsage.with(accountUsage: nil, in: plain) == plain)
        #expect(SettingsBillingUsage.with(accountUsage: .null, in: plain) == plain)
        #expect(SettingsBillingUsage.with(accountUsage: "unavailable", in: plain) == plain)
    }

    /// The app's runner leaves the main actor (`@concurrent`). NIGHTLY 4798990801801 trapped in the failure path right
    /// after it, because the runner's type was nonsending and the provider resumed off the main actor.
    @concurrent nonisolated static func failingRunner(_ cli: URL, _ args: [String]) async throws -> (Int32, Data, Data) {
        (1, Data(#"{"error":{"code":"cmux.billing.signed_out","message":"sign in"}}"#.utf8), Data())
    }

    @Test func aFailedReadFromAConcurrentRunnerAnswersOnTheMainActor() async {
        let billing = SettingsBillingUsage(cli: { URL(fileURLWithPath: "/bin/true") }, runCLI: Self.failingRunner)
        await #expect(throws: PageError.self) {
            try await billing.call(SettingsBillingUsage.summaryOp, params: .null, context: PageCallContext(page: "cmux.settings"))
        }
        MainActor.assertIsolated()
    }

    @Test func noPlanKeepsTheCLIsAnswer() {
        let none = JSONValue.object(["plan_id": .string("free"), "plan_name": .string("free"), "has_plan": .bool(false)])
        #expect(SettingsBillingUsage.named(none) { _ in "cmux NEXT Pro" } == none)
    }

    /// Signed out of Cloud, `cmux --json billing usage` fails. Through the app's own runner (the default, a
    /// `@concurrent` process runner) the failure path must still be on the main actor when it reads the reply:
    /// it trapped in `dispatch_assert_queue` there (rc/v2.0.0, 2026-12-10, same class as #54632).
    @Test func aSignedOutReadThroughTheAppsRunnerFailsOnTheMainActor() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-billing-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cli = folder.appendingPathComponent("cmux")
        let refusal = #"{"error":{"code":"cloud.signed_out","message":"sign in to cmux Cloud"}}"#
        try Data("#!/bin/sh\necho '\(refusal)' >&2\nexit 1\n".utf8).write(to: cli)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
        // The app's wiring: no runCLI, so the default runner runs.
        let billing = SettingsBillingUsage(cli: { cli })
        do {
            _ = try await billing.call(SettingsBillingUsage.summaryOp, params: .null, context: PageCallContext(page: "cmux.settings"))
            Issue.record("a failed read answered")
        } catch let error as PageError {
            #expect(error.code == "cloud.signed_out")
        }
        #expect(pthread_main_np() != 0) // pthread_main_np is available from async test contexts
    }

    // Switch Account crash (NIGHTLY 4798990801801, 2026-12-07): `call` awaited its CLI runner through a
    // caller-isolated function type holding the `@concurrent` `SettingsAgentIntegrations.run`. The call
    // returned on the cooperative pool, so the rest of the main-actor `call` ran off the main thread and
    // the failure branch's main-actor closure trapped in `swift_task_checkIsolated`. The runner types are
    // `@concurrent` now, so the caller hops back itself. These run the real `@concurrent` runners.

    @concurrent nonisolated static func concurrentAnswer(_: URL, _: [String]) async throws -> (Int32, Data, Data) {
        (0, Data((answer + "\n").utf8), Data())
    }

    @Test func aConcurrentRunnerReturnsToTheMainActorBeforeNamingThePlan() async throws {
        let named = NamedOn()
        let billing = SettingsBillingUsage(cli: { URL(fileURLWithPath: "/bin/true") },
                                           planName: { _ in named.mainThread = Thread.isMainThread; return "cmux NEXT Pro" },
                                           runCLI: Self.concurrentAnswer)
        let summary = try await billing.call(SettingsBillingUsage.summaryOp, params: .null, context: PageCallContext(page: "cmux.settings"))
        #expect(summary["plan_name"]?.stringValue == "cmux NEXT Pro")
        #expect(named.mainThread == true)
        #expect(pthread_main_np() != 0)
    }

    /// The crashing path itself: the app's live runner, a CLI that fails (as it can while the account
    /// changes), and the refusal built on the main actor instead of a trap.
    @Test func theLiveRunnersFailureIsARefusalNotATrap() async {
        let billing = SettingsBillingUsage(cli: { URL(fileURLWithPath: "/usr/bin/false") },
                                           runCLI: SettingsAgentIntegrations.run)
        await #expect(throws: PageError.self) {
            _ = try await billing.call(SettingsBillingUsage.summaryOp, params: .null, context: PageCallContext(page: "cmux.settings"))
        }
        #expect(pthread_main_np() != 0)
    }
}

/// Where the plan was named (the main-actor `planName` closure records it).
@MainActor private final class NamedOn { var mainThread: Bool? }
