import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextAppCore
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextDesign
import CmuxNextImportSuggestions
import CmuxNextOnboarding
import CmuxNextSettings
import CmuxNextTestSupport
import Foundation
import Testing

/// Classic's `cmux.json` through the real daemon, the settings file's one writer.
extension ClassicMigrationTests {
    @Test func classicSettingsComeOverThroughTheRealDaemon() async throws {
        let mac = try Mac()
        let suite = "cn-migrate-settings-\(UUID().uuidString)"
        let marker = try #require(UserDefaults(testSuiteName: suite))
        defer { marker.removePersistentDomain(forName: suite) }
        _ = try await launch(mac, answer: .unanswered) { services in
            let next = mac.root.appendingPathComponent(".config/cmux-next/cmux-next.json")
            let settings = SettingsController(writer: SettingsEditSender(services.daemon.settingsFile.edit(json:file:)), registry: ActionRegistry(catalog: []),
                                              design: DesignSettings(), fileURL: next, managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
            try await settings.importClassicConfig(marker: marker, classicURL: ClassicTestHome.fixture("settings.json"), preserveNextSidebarRowDefaults: true)
            let landed: [([String], CmuxNextSettings.JSONValue)] = [
                (["layout", "paneBorderColor"], .string("#112233")),
                (["onlyClassic", "mode"], .string("fast")),
                (["app", "language"], .string("ja")),
                (["app", "globalFontMagnification"], .number(120)),
                (["workspaces", "newPlacement"], .string("bottom")),
                (["sidebar", "workspaceRow", "progress"], .bool(false)),
                (["sessions", "resumeAgents"], .bool(false)),
                (["notifications", "dockBadge"], .bool(false)),
                (["notifications", "attention", "flash"], .bool(false)),
                (["shortcuts", "showModifierHoldHints"], .bool(false)),
                (["shortcuts", "bindings", "splitBrowserRight"], .string("cmd+opt+d")),
                (["ui", "calm"], .string("still")),
                (["ui", "newWorkspace", "icon"], .string("plus")),
            ]
            for (path, value) in landed {
                #expect(try await settings.file.value(at: path) == value, "\(path.joined(separator: "."))")
            }
            // Refused (not a number), and moved to their new keys.
            for path in [["terminal", "fontSize"], ["app", "newWorkspacePlacement"], ["paneBorderColor"]] {
                #expect(try await settings.file.value(at: path) == nil, "\(path.joined(separator: "."))")
            }
        }
    }

    /// Classic's workspaces came over and its settings did not: the message says so, not that the workspaces failed.
    @Test func aFailedSettingsImportDoesNotSayTheWorkspacesFailed() async throws {
        let mac = try Mac()
        let suite = "cn-migrate-settings-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        _ = try await launch(mac, answer: .unanswered) { services in
            let onboarding = services.onboarding
            onboarding.firstLaunchDefaults = defaults
            FirstLaunchOnboarding(defaults: defaults).recordClassicUpgrade()
            onboarding.classicMigrationConfirmation = nil
            onboarding.importClassicSettings = { throw CocoaError(.fileReadNoPermission) }
            _ = await AppOnboardingServices(owner: onboarding).migrateClassicAtLaunch(firstWorkspace: nil)
            #expect(onboarding.classicImportNotice == ImportSuggestionStrings.offerFailed("cmux Classic"))
            // Still to finish: the next launch tries the settings again.
            #expect(FirstLaunchOnboarding(defaults: defaults).classicRestorePending)
            let made = try mac.readLedger().workspaces.values.filter { $0.stage == "done" }
            #expect(!made.isEmpty, "fixture: no workspace came over")
        }
    }
}
