import Foundation
import Testing
@testable import CmuxMobileModel

/// Production launches remove stored developer settings, and mock content
/// needs the explicit developer switch.
@Suite struct DeveloperOptionsTests {
    @Test func productionSanitizationRemovesEveryDeveloperKey() throws {
        let suite = "cmuxMobile.tests.developer-options.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: DeveloperOptions.mockDataKey)
        defaults.set("terminal", forKey: DeveloperOptions.launchDemoKey)
        defaults.set(true, forKey: DeveloperOptions.relayOnlyKey)
        defaults.set("scroll,tui", forKey: DeveloperOptions.terminalDemoPhasesKey)
        defaults.set(true, forKey: "cmuxMobile.setupComplete")
        defaults.set("today", forKey: "devswitch.tabs.history")
        defaults.set("b", forKey: "devswitch.some.lane")
        defaults.set("today", forKey: "tabs-history-style")

        DeveloperOptions.removeStoredValues(from: defaults)

        // Every developer switch goes too, catalog or not: feature code reads them in any build.
        #expect(DevSwitches.storedKeys(in: defaults).isEmpty)
        #expect(defaults.object(forKey: "tabs-history-style") == nil)

        for key in DeveloperOptions.storedKeys {
            #expect(defaults.object(forKey: key) == nil, "\(key) survived")
        }
        // Only developer settings go; the person's own state stays.
        #expect(defaults.bool(forKey: "cmuxMobile.setupComplete"))
    }

    /// Settings > Internal is cmux INTERNAL's alone: no other shipping bundle id has it, and what
    /// it stores counts only where it is offered.
    @Test func internalSettingsAreTheInternalBuildsAlone() throws {
        #expect(InternalSettings.isOffered(bundleIdentifier: "dev.cmux.app.internal", environment: [:]))
        for other in ["com.cmux.app", "com.cmux.app.beta", "dev.cmux.mobile", "dev.cmux.mobile.prod", nil] {
            #expect(!InternalSettings.isOffered(bundleIdentifier: other, environment: [:]), "\(other ?? "nil") has the section")
        }
        // A DEBUG build can show it for a simulator check.
        #expect(InternalSettings.isOffered(bundleIdentifier: "dev.cmux.mobile", environment: [InternalSettings.environmentKey: "1"]))

        let suite = "cmuxMobile.tests.internal-settings.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(InternalSettings.workspacesIndicator(in: defaults, available: true) == nil)
        defaults.set("length", forKey: InternalSettings.workspacesIndicatorKey)
        #expect(InternalSettings.workspacesIndicator(in: defaults, available: true) == "length")
        #expect(InternalSettings.workspacesIndicator(in: defaults, available: false) == nil)
        // A value the section does not offer is no choice.
        defaults.set("proxy", forKey: InternalSettings.workspacesIndicatorKey)
        #expect(InternalSettings.workspacesIndicator(in: defaults, available: true) == nil)
        #expect(InternalSettings.workspacesIndicators.map(\.value).contains(InternalSettings.workspacesIndicatorDefault))

        // The chat's indicator: the same rule.
        #expect(InternalSettings.chatIndicator(in: defaults, available: true) == nil)
        defaults.set("length", forKey: InternalSettings.chatIndicatorKey)
        #expect(InternalSettings.chatIndicator(in: defaults, available: true) == "length")
        #expect(InternalSettings.chatIndicator(in: defaults, available: false) == nil)
        // The whole-chat indicators are the steady list's: cmux INTERNAL runs it with one of them chosen.
        #expect(InternalSettings.chatIndicatorNeedsSteadyList(in: defaults, available: true))
        #expect(!InternalSettings.chatIndicatorNeedsSteadyList(in: defaults, available: false))
        defaults.set("app", forKey: InternalSettings.chatIndicatorKey)
        #expect(InternalSettings.chatIndicator(in: defaults, available: true) == "app")
        #expect(InternalSettings.chatIndicatorNeedsSteadyList(in: defaults, available: true))
        defaults.set("pages", forKey: InternalSettings.chatIndicatorKey)
        #expect(!InternalSettings.chatIndicatorNeedsSteadyList(in: defaults, available: true))
        defaults.set("proxy", forKey: InternalSettings.chatIndicatorKey)
        #expect(InternalSettings.chatIndicator(in: defaults, available: true) == nil)
        #expect(!InternalSettings.chatIndicatorNeedsSteadyList(in: defaults, available: true))
        #expect(InternalSettings.chatIndicators.map(\.value).contains(InternalSettings.chatIndicatorDefault))
    }

    @Test func storedKeysCoverTheDeveloperPage() {
        let keys = Set(DeveloperOptions.storedKeys)
        #expect(keys.isSuperset(of: [DeveloperOptions.mockDataKey, DeveloperOptions.launchDemoKey, DeveloperOptions.relayOnlyKey,
                                     DeveloperOptions.blockUDPKey, DeveloperOptions.forceRelayKey,
                                     DeveloperOptions.proxyOnlyKey, DeveloperOptions.dropWireGuardKey]))
    }

    #if DEBUG
    @Test func mockContentOnlyWithTheExplicitSwitch() {
        #expect(!DeveloperOptions.mockContentEnabled(mockData: false, environment: [:]))
        #expect(!DeveloperOptions.mockContentEnabled(mockData: false, environment: ["CMUX_MOBILE_MOCK_AUTH": "0"]))
        #expect(DeveloperOptions.mockContentEnabled(mockData: true, environment: [:]))
        #expect(DeveloperOptions.mockContentEnabled(mockData: false, environment: ["CMUX_MOBILE_MOCK_AUTH": "1"]))
    }
    #endif

    @MainActor
    @Test func noMacMeansNoMadeUpWorkspace() {
        let backend = UnavailableWorkspaceCreationBackend()
        #expect(!backend.canCreate(on: "mac-studio"))
        #expect(backend.options(on: "mac-studio") == WorkspaceCreationOptions())
    }
}
