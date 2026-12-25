import Foundation
import Testing
@testable import CmuxTelemetryUplink

@Suite struct TelemetryPolicyTests {
    /// Every build x audience x developer switch x Share diagnostics choice.
    @Test func enablementTable() {
        for config in TelemetryBuildConfig.allCases {
            for isTeam in [false, true] {
                for developerSwitch in [false, true] {
                    for choice in [nil, false, true] as [Bool?] {
                        let suite = UserDefaults(suiteName: "telemetry-policy-\(UUID().uuidString)")!
                        TelemetryPreference.setUserChoice(choice, defaults: suite)
                        let policy = TelemetryEnablement(config: config, isTeam: isTeam,
                                                         appStoreShares: TelemetryPreference.appStoreShares(suite),
                                                         developerSwitch: developerSwitch)
                        let expected: Bool = switch config {
                        case .debug: developerSwitch
                        case .testFlight: true
                        case .appStore, .production: isTeam || (choice ?? false)
                        }
                        #expect(policy.isEnabled == expected, "\(config) team=\(isTeam) switch=\(developerSwitch) choice=\(String(describing: choice))")
                    }
                }
            }
        }
    }

    /// New installs and upgrades without a saved choice must both wait for opt-in.
    @Test func appStoreSharesOnlyAfterOptIn() throws {
        #expect(!TelemetryPreference.appStoreDefaultOn)
        let suite = "telemetry-default-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func enabled() -> Bool {
            TelemetryEnablement(config: .appStore, isTeam: false,
                                appStoreShares: TelemetryPreference.appStoreShares(defaults), developerSwitch: false).isEnabled
        }
        #expect(TelemetryPreference.userChoice(defaults) == nil)
        #expect(!enabled())
        TelemetryPreference.setUserChoice(false, defaults: defaults)
        #expect(!enabled())
        TelemetryPreference.setUserChoice(true, defaults: defaults)
        #expect(enabled())
        TelemetryPreference.setUserChoice(nil, defaults: defaults)
        #expect(!enabled())
    }

    @Test func appStoreFollowsTheChoiceItIsGivenAndTheTeamAlwaysSends() {
        let off = TelemetryEnablement(config: .appStore, isTeam: false, appStoreShares: false, developerSwitch: true)
        #expect(!off.isEnabled)
        #expect(TelemetryEnablement(config: .appStore, isTeam: false, appStoreShares: true, developerSwitch: false).isEnabled)
        #expect(TelemetryEnablement(config: .appStore, isTeam: true, appStoreShares: false, developerSwitch: false).isEnabled)
    }

    /// A stored Share diagnostics choice decides on every build and for every account: the team and cmux INTERNAL
    /// stop on "off", a Debug build sends on "on". Only a Debug build's developer switch still sends after "off".
    @Test func aStoredChoiceDecidesOnEveryBuild() {
        for config in TelemetryBuildConfig.allCases {
            for isTeam in [false, true] {
                #expect(TelemetryEnablement(config: config, isTeam: isTeam, appStoreShares: false, developerSwitch: false,
                                            userChoice: true).isEnabled, "\(config) team=\(isTeam) on")
                #expect(!TelemetryEnablement(config: config, isTeam: isTeam, appStoreShares: true, developerSwitch: false,
                                             userChoice: false).isEnabled, "\(config) team=\(isTeam) off")
            }
        }
        #expect(TelemetryEnablement(config: .debug, isTeam: false, appStoreShares: false, developerSwitch: true,
                                    userChoice: false).isEnabled)
        #expect(!TelemetryEnablement(config: .appStore, isTeam: false, appStoreShares: false, developerSwitch: true,
                                     userChoice: false).isEnabled)
    }

    @Test func channelFollowsTheBuild() {
        #expect(TelemetryBuildConfig(name: "Debug").channel == .dev)
        #expect(TelemetryBuildConfig(name: "Demo").channel == .dev)
        #expect(TelemetryBuildConfig(name: "TestFlight").channel == .nightly)
        #expect(TelemetryBuildConfig(name: "AppStore").channel == .production)
        #expect(TelemetryBuildConfig(name: "Production").channel == .production)
    }

    @Test func savingModesDeferASendUntilTheOutboxIsLarge() {
        let small = TelemetryConditions.largeOutboxBytes - 1
        #expect(TelemetryConditions.normal.allowsSend(outboxBytes: small))
        for conditions in [TelemetryConditions(isConstrained: true, isLowPower: false),
                           TelemetryConditions(isConstrained: false, isLowPower: true),
                           TelemetryConditions(isConstrained: true, isLowPower: true)] {
            #expect(!conditions.allowsSend(outboxBytes: small))
            #expect(conditions.allowsSend(outboxBytes: TelemetryConditions.largeOutboxBytes))
        }
    }

    @Test func remoteDialDefaultsOnAndReadsTheHealthBody() {
        #expect(TelemetryRemotePolicy(healthBody: Data(#"{"ok":true}"#.utf8)) == .default)
        #expect(TelemetryRemotePolicy(healthBody: Data("not json".utf8)) == .default)
        #expect(TelemetryRemotePolicy(healthBody: Data(#"{"telemetry":{"enabled":false,"sample_every":10}}"#.utf8))
            == TelemetryRemotePolicy(enabled: false, sampleEvery: 10))
        #expect(TelemetryRemotePolicy(healthBody: Data(#"{"telemetry":{"sample_every":0}}"#.utf8)) == .default)
    }

    @Test func diagnosticCodeIsTheFirstEightHexCharactersUpperCase() {
        let id = UUID(uuidString: "abcd1234-0000-4000-8000-000000000001")!
        #expect(TelemetryClient.diagnosticCode(for: id) == "ABCD-1234")
        #expect(Rig.client().diagnosticCode == "ABCD-1234")
    }

    @Test func installIDIsMadeOnceAndKept() {
        let suite = UserDefaults(suiteName: "telemetry-install-\(UUID().uuidString)")!
        let first = TelemetryInstallID.loadOrCreate(suite)
        #expect(TelemetryInstallID.loadOrCreate(suite) == first)
    }

    @Test func clientBlockUsesTheWireNames() throws {
        let data = try JSONEncoder().encode(Rig.client(config: "AppStore"))
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(json.keys) == ["install_id", "session_id", "channel", "app_version", "build", "config", "simulator", "model", "os"])
        #expect(json["channel"] as? String == "production")
        #expect(json["simulator"] as? Bool == false)
    }
}
