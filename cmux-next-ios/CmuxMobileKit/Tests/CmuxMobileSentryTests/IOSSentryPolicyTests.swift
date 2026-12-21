import CmuxConnectivityTelemetry
import CmuxTelemetryUplink
import Foundation
import Testing

@testable import CmuxMobileSentry

@Suite struct IOSSentryPolicyTests {
    struct Row: Sendable, CustomTestStringConvertible {
        let config: IOSSentryConfig
        let audience: ConnectivityAudience
        let shares: Bool
        let runs: Bool
        var testDescription: String { "\(config) \(audience) shares=\(shares) -> \(runs)" }
    }

    /// Every build x audience x Share choice. The DSN is a separate gate (IOSSentryBuildTests).
    static let table: [Row] = [
        // A developer's own build: always.
        Row(config: .debug, audience: .team, shares: false, runs: true),
        Row(config: .debug, audience: .everyone, shares: false, runs: true),
        Row(config: .debug, audience: .everyone, shares: true, runs: true),
        // Production and Release (never uploaded): the team's accounts only, whatever the switch says.
        Row(config: .production, audience: .team, shares: false, runs: true),
        Row(config: .production, audience: .everyone, shares: false, runs: false),
        Row(config: .production, audience: .everyone, shares: true, runs: false),
        // TestFlight (cmux INTERNAL): always, whatever the switch says.
        Row(config: .testFlight, audience: .team, shares: false, runs: true),
        Row(config: .testFlight, audience: .everyone, shares: false, runs: true),
        Row(config: .testFlight, audience: .everyone, shares: true, runs: true),
        // App Store: the team always; everyone else only when crash reports are on.
        Row(config: .appStore, audience: .team, shares: false, runs: true),
        Row(config: .appStore, audience: .team, shares: true, runs: true),
        Row(config: .appStore, audience: .everyone, shares: false, runs: false),
        Row(config: .appStore, audience: .everyone, shares: true, runs: true),
    ]

    @Test(arguments: table)
    func whoRuns(row: Row) {
        let policy = IOSSentryPolicy(config: row.config, audience: row.audience, appStoreCrashReports: row.shares)
        #expect(policy.allowsSentry == row.runs)
    }

    @Test func theTableCoversEveryBuildAndAudience() {
        for config in IOSSentryConfig.allCases {
            for audience in ConnectivityAudience.allCases {
                #expect(Self.table.contains { $0.config == config && $0.audience == audience })
            }
        }
    }

    @Test func environmentFollowsTheChannel() {
        #expect(IOSSentryConfig.debug.environment == "dev")
        #expect(IOSSentryConfig.production.environment == "dev")
        #expect(IOSSentryConfig.testFlight.environment == "nightly")
        #expect(IOSSentryConfig.appStore.environment == "production")
    }

    @Test func configNamesMatchTheWireContract() {
        #expect(IOSSentryConfig.allCases.map(\.rawValue) == ["Debug", "Production", "TestFlight", "AppStore"])
    }

    @Test func crashReportsAreOnForANewAppStoreInstallAndHonourAnOptOut() throws {
        let defaults = try #require(UserDefaults(suiteName: "IOSSentryPolicyTests.\(UUID().uuidString)"))
        #expect(TelemetryPreference.crashReportsDefaultOn)
        #expect(TelemetryPreference.crashReportsChoice(defaults) == nil)
        #expect(TelemetryPreference.appStoreSendsCrashReports(defaults))
        // Usage sharing keeps its own default, off.
        #expect(!TelemetryPreference.appStoreShares(defaults))
        TelemetryPreference.setCrashReportsChoice(false, defaults: defaults)
        #expect(!TelemetryPreference.appStoreSendsCrashReports(defaults))
        TelemetryPreference.setCrashReportsChoice(true, defaults: defaults)
        #expect(TelemetryPreference.appStoreSendsCrashReports(defaults))
    }

    /// Someone who turned Share diagnostics off before crash reports had their own switch keeps them off.
    @Test func aShareDiagnosticsOptOutFromBeforeTheSplitKeepsCrashReportsOff() throws {
        let defaults = try #require(UserDefaults(suiteName: "IOSSentryPolicyTests.\(UUID().uuidString)"))
        defaults.set(false, forKey: TelemetryPreference.key)
        #expect(!TelemetryPreference.appStoreSendsCrashReports(defaults))
        defaults.set(true, forKey: TelemetryPreference.key)
        #expect(TelemetryPreference.appStoreSendsCrashReports(defaults))
    }

    /// After the split, the usage switch never moves crash reports.
    @Test func flippingShareDiagnosticsLeavesCrashReportsAlone() throws {
        let defaults = try #require(UserDefaults(suiteName: "IOSSentryPolicyTests.\(UUID().uuidString)"))
        TelemetryPreference.setUserChoice(true, defaults: defaults)
        TelemetryPreference.setUserChoice(false, defaults: defaults)
        #expect(!TelemetryPreference.appStoreShares(defaults))
        #expect(TelemetryPreference.appStoreSendsCrashReports(defaults))
        TelemetryPreference.setCrashReportsChoice(false, defaults: defaults)
        TelemetryPreference.setUserChoice(true, defaults: defaults)
        #expect(!TelemetryPreference.appStoreSendsCrashReports(defaults))
    }
}
