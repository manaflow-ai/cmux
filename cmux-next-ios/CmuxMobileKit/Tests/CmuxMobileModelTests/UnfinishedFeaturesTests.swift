import Foundation
import Testing
@testable import CmuxMobileModel

/// Screen Sharing, Launch Claude Teams and Launch Codex Teams are hidden for v1 (Aziz,
/// 2026-12-03). One gate each (`UnfinishedFeature`): Release builds keep them off whatever is
/// stored; DEV builds read `devswitch.features.<name>`, off by default.
@Suite(.serialized) struct UnfinishedFeaturesTests {
    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let suite = "cmuxMobile.tests.unfinished.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }

    @Test func releaseBuildsKeepEveryFeatureOffWhateverIsStored() {
        for feature in UnfinishedFeature.allCases {
            #expect(!feature.releaseEnabled)
            for stored in [nil, "on", "off", "yes", ""] as [String?] {
                #expect(!feature.isEnabled(stored: stored, readsDevSwitch: false), "\(feature) \(String(describing: stored))")
            }
        }
    }

    @Test func devBuildsReadTheSwitchOffByDefault() {
        for feature in UnfinishedFeature.allCases {
            #expect(!feature.isEnabled(stored: nil, readsDevSwitch: true))
            #expect(!feature.isEnabled(stored: "off", readsDevSwitch: true))
            #expect(!feature.isEnabled(stored: "bogus", readsDevSwitch: true))
            #expect(feature.isEnabled(stored: "on", readsDevSwitch: true))
        }
    }

    @Test func eachFeatureHasOneCatalogSwitchOffByDefault() throws {
        #expect(UnfinishedFeature.allCases.map(\.switchName) == ["features.screenSharing", "features.claudeTeams", "features.codexTeams",
                                                                   "features.chiefCalls", "features.webrtcTransport",
                                                                   "features.matchMacTheme", "features.longPressMenus",
                                                                   "features.voice", "features.voiceControl"])
        for feature in UnfinishedFeature.allCases {
            let entry = try #require(DevSwitches.named(feature.switchName), "\(feature) is in DevSwitches.all")
            #expect(entry.defaultValue == "off")
            #expect(entry.allows("on") && entry.allows("off"))
            #expect(entry.key == feature.switchKey)
            #expect(feature.switchKey == "devswitch.\(feature.switchName)")
        }
    }

    /// The switch flips live: what `DevSwitches.apply` stores (Settings, the link, switch.sh) is
    /// what the gate reads next.
    @Test func applyingTheSwitchTurnsTheFeatureOnAndOff() throws {
        try withDefaults { defaults in
            for feature in UnfinishedFeature.allCases {
                #expect(!feature.isEnabled(in: defaults))
                DevSwitches.apply(.set(name: feature.switchName, value: "on"), to: defaults)
                #expect(feature.isEnabled(in: defaults) == UnfinishedFeature.readsDevSwitch)
                DevSwitches.apply(.reset(name: feature.switchName), to: defaults)
                #expect(!feature.isEnabled(in: defaults))
            }
        }
    }

    /// Each team launch is behind its own feature: one on leaves the other hidden.
    @Test func teamLaunchesFollowTheirOwnSwitch() throws {
        #expect(AgentTeamsLaunch.claude.feature == .claudeTeams)
        #expect(AgentTeamsLaunch.codex.feature == .codexTeams)
        try withDefaults { defaults in
            #expect(AgentTeamsLaunch.offered(in: defaults).isEmpty)
            guard UnfinishedFeature.readsDevSwitch else { return }
            defaults.set("on", forKey: UnfinishedFeature.claudeTeams.switchKey)
            #expect(AgentTeamsLaunch.offered(in: defaults) == [.claude])
            defaults.set("on", forKey: UnfinishedFeature.codexTeams.switchKey)
            #expect(AgentTeamsLaunch.offered(in: defaults) == [.claude, .codex])
            defaults.set("off", forKey: UnfinishedFeature.claudeTeams.switchKey)
            #expect(AgentTeamsLaunch.offered(in: defaults) == [.codex])
        }
    }
}
