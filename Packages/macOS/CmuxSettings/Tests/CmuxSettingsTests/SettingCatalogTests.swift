import Foundation
import Testing
@testable import CmuxSettings

@Suite("SettingCatalog")
struct SettingCatalogTests {
    @Test func eachKeyHasUniqueId() {
        let ids = SettingCatalog().all.map(\.id)
        #expect(ids.count == Set(ids).count)
    }

    @Test func userDefaultsStorageKeysAreUnique() {
        let expectedAliases: [String: Set<String>] = [
            "ampHooksEnabled": [
                "automation.ampIntegration",
                "integrations.amp.hooksEnabled",
            ],
            "claudeCodeCustomClaudePath": [
                "automation.claudeBinaryPath",
                "integrations.claudeCode.customClaudePath",
            ],
            "claudeCodeHooksEnabled": [
                "automation.claudeCodeIntegration",
                "integrations.claudeCode.hooksEnabled",
            ],
            "piHooksEnabled": [
                "automation.piIntegration",
                "integrations.pi.hooksEnabled",
            ],
            "codexHooksEnabled": [
                "automation.codexIntegration",
                "integrations.codex.hooksEnabled",
            ],
            "cursorHooksEnabled": [
                "automation.cursorIntegration",
                "integrations.cursor.hooksEnabled",
            ],
            "geminiHooksEnabled": [
                "automation.geminiIntegration",
                "integrations.gemini.hooksEnabled",
            ],
            "kiroHooksEnabled": [
                "automation.kiroIntegration",
                "integrations.kiro.hooksEnabled",
            ],
            "kiroNotificationLevel": [
                "automation.kiroNotificationLevel",
                "integrations.kiro.notificationLevel",
            ],
            "ripgrepCustomBinaryPath": [
                "automation.ripgrepBinaryPath",
                "integrations.ripgrep.customBinaryPath",
            ],
            "suppressSubagentNotifications": [
                "automation.suppressSubagentNotifications",
                "integrations.suppressSubagentNotifications",
            ],
            "sidebarActiveTabIndicatorStyle": [
                "sidebar.activeTabIndicatorStyle",
                "workspaceColors.indicatorStyle",
            ],
            "sidebarNotificationBadgeColorHex": [
                "sidebar.notificationBadgeColor",
                "workspaceColors.notificationBadgeColor",
            ],
            "sidebarSelectionColorHex": [
                "sidebar.selectionColor",
                "workspaceColors.selectionColor",
            ],
        ]

        var idsByStorageKey: [String: Set<String>] = [:]
        for entry in SettingCatalog().all {
            if case let .userDefaults(storageKey, _, _) = entry.kind {
                idsByStorageKey[storageKey, default: []].insert(entry.id)
            }
        }

        let aliases = idsByStorageKey.filter { $0.value.count > 1 }
        #expect(aliases == expectedAliases)

        for storageKey in expectedAliases.keys {
            #expect(idsByStorageKey[storageKey] == expectedAliases[storageKey])
        }
    }

    @Test func jsonBackedKeysUseTheirIdAsPath() {
        for entry in SettingCatalog().all where entry.kind == .jsonConfig {
            #expect(!entry.id.isEmpty)
            #expect(entry.id.contains("."))
        }
    }

    @Test func allReachesEverySection() {
        // Sanity check: the recursive Mirror walk picks up keys from every
        // nested section. Concretely, both `app.appearance` and
        // `automation.socketPassword` must appear in `all`.
        let ids = Set(SettingCatalog().all.map(\.id))
        #expect(ids.contains("app.appearance"))
        #expect(ids.contains("app.focusHistoryIncludesPanesAndTabs"))
        #expect(ids.contains("paneBorderColor"))
        #expect(ids.contains("activePaneBorderColor"))
        #expect(ids.contains("mobile.iOSPairingHost.enabled"))
        #expect(ids.contains("mobile.artifactFolderAccess"))
        #expect(ids.contains("mobile.browserTunnel.allowOtherHosts"))
        #expect(ids.contains("automation.socketControlMode"))
        #expect(ids.contains("automation.socketPassword"))
        #expect(ids.contains("automation.canonicalAgentScratch"))
    }

    @Test func browserCatalogIncludesDefaultZoomLevel() {
        let ids = Set(SettingCatalog().browser.all.map(\.id))
        #expect(ids.contains("browser.defaultZoomLevel"))
    }

    @Test func dividerDoubleClickDefaultsOnAndPersistsOverrides() throws {
        let entry = try #require(SettingCatalog().all.first { $0.id == "app.equalizeSplitsOnDividerDoubleClick" })
        #expect(entry.userDefaultsDefaultValue as? Bool == true)
        let suite = "divider-double-click-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        guard case .userDefaults(let key, _, _) = entry.kind else {
            Issue.record("Expected a defaults setting")
            return
        }
        defaults.set(false, forKey: key)
        #expect(entry.jsonValueInUserDefaults(defaults) as? Bool == false)
        defaults.set(true, forKey: key)
        #expect(entry.jsonValueInUserDefaults(defaults) as? Bool == true)
    }

    @Test func equalizeSplitsOnCreateDefaultsOff() {
        #expect(!SettingCatalog().app.equalizeSplitsOnCreate.defaultValue)
    }

    @Test func focusHistoryDefaultsToWorkspacesOnly() {
        #expect(!SettingCatalog().app.focusHistoryIncludesPanesAndTabs.defaultValue)
    }

    @Test func adaptiveDefaultTerminalThemeDefaultsOnForUntouchedConfigs() {
        #expect(SettingCatalog().terminal.adaptiveDefaultTheme.defaultValue)
    }

    @Test func runawayMemoryGuardrailDefaultsOffForUntouchedConfigs() {
        #expect(!SettingCatalog().terminal.runawayMemoryGuardrailEnabled.defaultValue)
    }

    @Test func hardWrapReflowOnCopyDefaultsOff() {
        #expect(!SettingCatalog().terminal.reflowHardWrapOnCopy.defaultValue)
    }

    @Test func unsafePasteConfirmationDefaultsOnAndAllowsOptOut() throws {
        let key = SettingCatalog().terminal.confirmUnsafePaste
        let suite = "unsafe-paste-confirmation-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(key.value(in: defaults))
        key.set(false, in: defaults)
        #expect(!key.value(in: defaults))
        key.removeValue(in: defaults)
        #expect(key.value(in: defaults))
    }

    @Test func keyIdsMatchTheirSectionPrefix() {
        // Each key's dotted id must start with its section's prefix; this is
        // the convention that lets the JSON store use `id` as the JSON path.
        let catalog = SettingCatalog()
        for key in catalog.app.all { #expect(key.id.hasPrefix("app.")) }
        for key in catalog.mobile.all { #expect(key.id.hasPrefix("mobile.")) }
        for key in catalog.automation.all { #expect(key.id.hasPrefix("automation.")) }
        #expect(catalog.paneChrome.paneBorderColorHex.id == "paneBorderColor")
        #expect(catalog.paneChrome.activePaneBorderColorHex.id == "activePaneBorderColor")
    }
}
