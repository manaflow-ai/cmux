import AppKit
import CmuxFoundation
import CmuxSettings
import Foundation
import SwiftUI
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

/// `workspaceColors.showRailWithSolidFill`: the Left Rail color rail on
/// Solid Fill rows (manaflow-ai/cmux#7460, manaflow-ai/cmux#8896).
@Suite("Workspace colors rail with Solid Fill")
struct WorkspaceColorsSolidFillRailTests {
    private static let customHex = "#C0392B"

    private func railHex(
        _ style: WorkspaceIndicatorStyle,
        customColorHex: String? = WorkspaceColorsSolidFillRailTests.customHex,
        colorScheme: ColorScheme,
        showRailWithSolidFill: Bool? = nil
    ) -> String? {
        guard let showRailWithSolidFill else {
            return sidebarWorkspaceRowExplicitRailNSColor(
                activeTabIndicatorStyle: style,
                customColorHex: customColorHex,
                colorScheme: colorScheme
            )?.hexString()
        }
        return sidebarWorkspaceRowExplicitRailNSColor(
            activeTabIndicatorStyle: style,
            customColorHex: customColorHex,
            colorScheme: colorScheme,
            showRailWithSolidFill: showRailWithSolidFill
        )?.hexString()
    }

    @Test
    func solidFillDrawsWorkspaceColorRailOnlyWhenEnabled() throws {
        #expect(!SettingCatalog().workspaceColors.showRailWithSolidFill.defaultValue)
        for scheme in [ColorScheme.light, .dark] {
            let leftRailHex = try #require(railHex(.leftRail, colorScheme: scheme))

            // Off by default, so Solid Fill rows keep drawing no rail.
            #expect(railHex(.solidFill, colorScheme: scheme) == nil)
            #expect(railHex(.solidFill, colorScheme: scheme, showRailWithSolidFill: false) == nil)

            // On, a colored Solid Fill row gets the same bright rail as Left Rail.
            #expect(railHex(.solidFill, colorScheme: scheme, showRailWithSolidFill: true) == leftRailHex)
            // Rows without a workspace color still draw no rail.
            #expect(railHex(.solidFill, customColorHex: nil, colorScheme: scheme, showRailWithSolidFill: true) == nil)

            // Left Rail ignores the setting.
            #expect(railHex(.leftRail, colorScheme: scheme, showRailWithSolidFill: true) == leftRailHex)
            #expect(railHex(.leftRail, customColorHex: nil, colorScheme: scheme, showRailWithSolidFill: true) == nil)

            // Solid Fill paints the selected row with the selection color
            // instead of its workspace color. The rail takes no selection
            // state, so selected and unselected rows get the same rail.
            func fillHex(isActive: Bool) -> String? {
                sidebarWorkspaceRowBackgroundStyle(
                    activeTabIndicatorStyle: .solidFill,
                    isActive: isActive,
                    isMultiSelected: false,
                    customColorHex: Self.customHex,
                    colorScheme: scheme,
                    sidebarSelectionColorHex: nil
                ).color?.hexString()
            }
            #expect(fillHex(isActive: true) != fillHex(isActive: false))
        }
    }

    @Test
    func settingsFileParsesShowRailWithSolidFill() throws {
        // Isolated suite and no Application Support fallback, so neither the
        // machine's shared defaults nor its settings file can leak in.
        let suiteName = "WorkspaceColorsSolidFillRailTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let key = SettingCatalog().workspaceColors.showRailWithSolidFill
        #expect(SidebarTabItemSettingsSnapshot(defaults: defaults).showRailWithSolidFill == key.defaultValue)

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(suiteName, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        func load(_ value: String, named name: String) throws -> Bool {
            let file = directory.appendingPathComponent(name, isDirectory: false)
            try Data("{\"workspaceColors\":{\"showRailWithSolidFill\":\(value)}}".utf8).write(to: file)
            _ = KeyboardShortcutSettingsFileStore(
                primaryPath: file.path,
                fallbackPath: nil,
                additionalFallbackPaths: [],
                notificationCenter: NotificationCenter(),
                userDefaults: defaults,
                languageSettingsStore: LanguageSettingsStore(defaults: defaults, domainName: suiteName),
                startWatching: false
            )
            return SidebarTabItemSettingsSnapshot(defaults: defaults).showRailWithSolidFill
        }

        #expect(try load("true", named: "on.json") == true)
        #expect(try load("false", named: "off.json") == false)
        // A non-boolean value is rejected, so the setting reverts to its default.
        #expect(try load("true", named: "on-again.json") == true)
        #expect(try load("\"yes\"", named: "invalid.json") == key.defaultValue)
    }
}
