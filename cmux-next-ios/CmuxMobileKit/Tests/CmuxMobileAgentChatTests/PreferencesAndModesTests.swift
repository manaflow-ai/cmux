@testable import CmuxMobileAgentChat
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import Testing

@Suite struct PlanModeSwitchTests {
    @Test func claudeModesGetASwitchBackToDefault() throws {
        let modes = [ACPMode(id: "default", name: "Default"), ACPMode(id: "acceptEdits", name: "Accept Edits"),
                     ACPMode(id: "plan", name: "Plan Mode"), ACPMode(id: "bypassPermissions", name: "Bypass")]
        let plan = try #require(PlanModeSwitch(modes: modes))
        #expect(plan.mode(on: true) == "plan")
        #expect(plan.mode(on: false) == "default")
        #expect(plan.isOn(currentModeID: "plan"))
        #expect(!plan.isOn(currentModeID: "acceptEdits"))
    }

    @Test func noPlanModeOrNoModesHidesTheSwitch() {
        #expect(PlanModeSwitch(modes: []) == nil)
        #expect(PlanModeSwitch(modes: [ACPMode(id: "read-only", name: "Read Only"), ACPMode(id: "auto", name: "Auto")]) == nil)
        #expect(PlanModeSwitch(modes: [ACPMode(id: "plan", name: "Plan")]) == nil)
    }

    @Test func leavesPlanForTheFirstOtherModeWithoutADefault() throws {
        let plan = try #require(PlanModeSwitch(modes: [ACPMode(id: "plan", name: "Plan"), ACPMode(id: "auto", name: "Auto")]))
        #expect(plan.mode(on: false) == "auto")
    }
}

/// The phone, the Mac and acpmux name the same modes Full access: the phone's markers are the
/// ones in cmux-tui/spec/full-access-modes.json (the Mac's FullAccessModeRuleTests checks its own).
@Suite struct PhoneFullAccessModeRuleTests {
    @Test func theMarkersMatchTheSharedSpec() throws {
        var root = URL(fileURLWithPath: CheckoutPath.of(#filePath))
        while !FileManager.default.fileExists(atPath: root.appendingPathComponent("cmux-tui/spec").path) {
            let parent = root.deletingLastPathComponent()
            try #require(parent.path != root.path, "no cmux-tui/spec above \(#filePath)")
            root = parent
        }
        let data = try Data(contentsOf: root.appendingPathComponent("cmux-tui/spec/full-access-modes.json"))
        let spec = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(spec["markers"] as? [String] == ACPMode.fullAccessMarkers)
    }

    @Test func idsAreFoldedBeforeMatching() {
        for id in ["bypassPermissions", "agent-full-access", "danger-full-access", "yolo", "Auto Approve", "allowAll"] {
            #expect(ACPMode.isFullAccess(id), "\(id)")
        }
        for id in ["default", "agent", "ask", "read-only", "plan", "acceptEdits", "full-auto"] {
            #expect(!ACPMode.isFullAccess(id), "\(id)")
        }
    }
}

@MainActor
@Suite struct ComposerPreferenceTests {
    /// Settings writes through `SettingsStore`; the terminal, code cards and
    /// the composer read `CmuxMobilePreferences`: the keys and defaults must agree.
    @Test func settingsStoreAndPreferencesShareKeys() throws {
        let suite = "cmuxMobile.prefs.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        #expect(CmuxMobilePreferences.terminalFontSize(defaults) == settings.terminalFontSize)
        #expect(CmuxMobilePreferences.wrapCode(defaults) == settings.wrapCode)
        #expect(CmuxMobilePreferences.keyClicks(defaults) == settings.keyClicks)
        #expect(CmuxMobilePreferences.terminalJumpToBottom(defaults) == settings.terminalJumpToBottom)
        #expect(settings.terminalJumpToBottom)
        #expect(CmuxMobilePreferences.predictiveEcho(defaults) == settings.predictiveEcho)
        // Off by default (Aziz, 2026-12-04), in both readers.
        #expect(!CmuxMobilePreferences.predictiveEcho(defaults))
        #expect(SettingsStore.defaultPredictiveEcho == CmuxMobilePreferences.defaultPredictiveEcho)
        #expect(CmuxMobilePreferences.dismissKeyboardAfterSend(defaults) == settings.dismissKeyboardAfterSend)
        #expect(!CmuxMobilePreferences.steersFollowUps(defaults))
        // Queueing on (the default), Send and Return still steer, as the Mac's Return does; only
        // Queue waits for the turn.
        #expect(CmuxMobilePreferences.steersMidTurn(queue: false, defaults))
        #expect(!CmuxMobilePreferences.steersMidTurn(queue: true, defaults))

        settings.terminalFontSize = 17
        settings.wrapCode = true
        settings.keyClicks = false
        settings.terminalJumpToBottom = false
        settings.predictiveEcho = true
        #expect(CmuxMobilePreferences.predictiveEcho(defaults))
        settings.predictiveEcho = false
        settings.dismissKeyboardAfterSend = false
        settings.followUp = .steer
        #expect(CmuxMobilePreferences.terminalFontSize(defaults) == 17)
        #expect(CmuxMobilePreferences.wrapCode(defaults))
        #expect(!CmuxMobilePreferences.keyClicks(defaults))
        #expect(!CmuxMobilePreferences.terminalJumpToBottom(defaults))
        #expect(!CmuxMobilePreferences.predictiveEcho(defaults))
        #expect(!CmuxMobilePreferences.dismissKeyboardAfterSend(defaults))
        #expect(CmuxMobilePreferences.steersFollowUps(defaults))
        // Queueing off, Queue steers too, as the Mac's ⌘Return does.
        #expect(CmuxMobilePreferences.steersMidTurn(queue: true, defaults))

        settings.terminalFontSize = 99
        #expect(CmuxMobilePreferences.terminalFontSize(defaults) == CmuxMobilePreferences.terminalFontSizes.upperBound)

        // Ultra mode: Auto by default, stored under the key the WireGuard dial reads.
        #expect(settings.ultra == .auto)
        #expect(CmuxMobilePreferences.Key.ultra == "cmuxMobile.settings.ultra")
        #expect(defaults.string(forKey: CmuxMobilePreferences.Key.ultra) == "auto")
        settings.ultra = .always
        #expect(defaults.string(forKey: CmuxMobilePreferences.Key.ultra) == "always")
    }

    @Test func theEarlierUltraOnCellularSwitchReadsAsAlways() throws {
        let suite = "cmuxMobile.prefs.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "cmuxMobile.settings.ultraOnCellular")
        let settings = SettingsStore(defaults: defaults)
        #expect(settings.ultra == .always)
        #expect(defaults.string(forKey: CmuxMobilePreferences.Key.ultra) == "always")
        #expect(defaults.object(forKey: "cmuxMobile.settings.ultraOnCellular") == nil)
    }

    @Test func predictiveEchoIsOffOnAFreshInstall() throws {
        let suite = "cmuxMobile.prefs.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        CmuxMobilePreferences.migratePredictiveEchoDefault(defaults)
        #expect(!CmuxMobilePreferences.predictiveEcho(defaults))
        #expect(!SettingsStore(defaults: defaults).predictiveEcho)
    }

    /// An install from before the default became off may hold a stored "on": it goes once, at
    /// launch, and the install reads off, in Settings and in the terminal.
    @Test func aStoredOnFromTheOldDefaultIsResetOnce() throws {
        let suite = "cmuxMobile.prefs.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: CmuxMobilePreferences.Key.predictiveEcho)
        CmuxMobilePreferences.migratePredictiveEchoDefault(defaults)
        #expect(defaults.object(forKey: CmuxMobilePreferences.Key.predictiveEcho) == nil)
        #expect(!CmuxMobilePreferences.predictiveEcho(defaults))
        #expect(!SettingsStore(defaults: defaults).predictiveEcho)
    }

    /// Turned on after the move, it stays on: later launches do not reset it again.
    @Test func turnedOnAfterTheResetItStaysOn() throws {
        let suite = "cmuxMobile.prefs.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: CmuxMobilePreferences.Key.predictiveEcho)
        CmuxMobilePreferences.migratePredictiveEchoDefault(defaults)
        let settings = SettingsStore(defaults: defaults)
        #expect(!settings.predictiveEcho)
        settings.predictiveEcho = true
        for _ in 0..<2 { CmuxMobilePreferences.migratePredictiveEchoDefault(defaults) }
        #expect(CmuxMobilePreferences.predictiveEcho(defaults))
        #expect(SettingsStore(defaults: defaults).predictiveEcho)
    }

    /// A stored "off" is the new default already: it stays off.
    @Test func aStoredOffStaysOff() throws {
        let suite = "cmuxMobile.prefs.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: CmuxMobilePreferences.Key.predictiveEcho)
        CmuxMobilePreferences.migratePredictiveEchoDefault(defaults)
        #expect(!CmuxMobilePreferences.predictiveEcho(defaults))
        #expect(!SettingsStore(defaults: defaults).predictiveEcho)
    }

    @Test func liveSessionsHideCheckpoints() {
        let summary = AgentSessionSummary(id: "s", name: "S", harness: "claude", agentName: "Claude", cwd: "/tmp",
                                          workspaceTitle: "w", macName: "Mac")
        #expect(!DisconnectedAgentSource(summary: summary).supportsCheckpoints)
        #if DEBUG
        #expect(MockAgentSession(summary: summary, sleep: { _ in }).supportsCheckpoints)
        #endif
    }
}
