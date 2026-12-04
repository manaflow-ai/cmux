import Foundation
import Testing
@testable import CmuxMobileModel

/// Settings > Appearance's card styles (``AppearanceCardStyle``, I39): the DEV switch lists every style,
/// defaults to today's cards, and a release build always draws today's.
@Suite(.serialized) struct AppearanceCardStyleTests {
    @Test func theSwitchListsEveryStyleAndDefaultsToToday() throws {
        let entry = try #require(DevSwitches.named(AppearanceCardStyle.switchName))
        #expect(AppearanceCardStyle.switchKey == "devswitch.settings.appearanceCards")
        #expect(entry.key == AppearanceCardStyle.switchKey)
        #expect(entry.defaultValue == AppearanceCardStyle.current.rawValue)
        #expect(entry.options.map(\.value) == AppearanceCardStyle.allCases.map(\.rawValue))
    }

    @Test func aDeveloperBuildFollowsTheSwitch() {
        for style in AppearanceCardStyle.allCases {
            #expect(AppearanceCardStyle.resolve(stored: style.rawValue, readsDevSwitch: true) == style)
        }
        #expect(AppearanceCardStyle.resolve(stored: nil, readsDevSwitch: true) == .current)
        #expect(AppearanceCardStyle.resolve(stored: "bogus", readsDevSwitch: true) == .current)
    }

    @Test func aReleaseBuildDrawsTodaysCards() {
        for stored in [nil, "prompt", "workspace", "chevron", "type", "glass", "junk"] as [String?] {
            #expect(AppearanceCardStyle.resolve(stored: stored, readsDevSwitch: false) == .current, "\(String(describing: stored))")
        }
    }

    @Test func theSwitchAppliesThroughTheCatalog() throws {
        let suite = "cmuxMobile.tests.appearancecards.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let name = AppearanceCardStyle.switchName
        #expect(DevSwitches.apply(.set(name: name, value: "glass"), to: defaults) == .set(name: name, value: "glass"))
        #expect(AppearanceCardStyle.resolve(stored: defaults.string(forKey: AppearanceCardStyle.switchKey), readsDevSwitch: true) == .glass)
        #expect(DevSwitches.apply(.set(name: name, value: "neon"), to: defaults) == .refused(name: name, value: "neon"))
        DevSwitches.apply(.reset(name: name), to: defaults)
        #expect(AppearanceCardStyle.resolve(stored: defaults.string(forKey: AppearanceCardStyle.switchKey), readsDevSwitch: true) == .current)
    }
}
