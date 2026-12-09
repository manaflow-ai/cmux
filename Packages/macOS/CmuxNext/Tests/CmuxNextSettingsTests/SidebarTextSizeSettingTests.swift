@testable import CmuxNextSettings
import CmuxNextActions
import CmuxNextDesign
import Foundation
import Testing

/// `sidebar.textSize` is retired (2026-12-08): no other area had its own text size, and Density
/// (`appearance.density`) already scales the sidebar with the rest of the app. The row is gone from every
/// surface, a file that still sets it no longer changes the sidebar, and a launch migration moves a larger
/// size to the nearest larger Density (`SidebarTextSizeMigration`), so the person's sidebar stays large.
@MainActor @Suite(.serialized) struct SidebarTextSizeSettingTests {
    private func snapshot(_ size: JSONValue?) -> CmuxConfigSnapshot {
        let root: JSONValue = size.map { .object(["sidebar": .object(["textSize": $0])]) } ?? .object([:])
        return CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: [])
    }

    private func controller(_ root: [String: Any]) throws -> (SettingsController, URL) {
        let home = FileManager.default.temporaryDirectory.appending(path: "cn-sidebar-text-size-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let url = home.appending(path: "cmux-next.json")
        try JSONSerialization.data(withJSONObject: root).write(to: url)
        let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: DesignSettings(), fileURL: url,
                                          managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
        return (settings, home)
    }

    private func stored(_ home: URL) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: Data(contentsOf: home.appending(path: "cmux-next.json"))) as? [String: Any] ?? [:]
    }

    @Test func noSurfaceListsTheRowAnyMore() {
        #expect(SettingsSchema.descriptor(for: ["sidebar", "textSize"]) == nil)
        #expect(!SettingsSchema.agentSettableKeys.contains("sidebar.textSize"))
        #expect(SettingsSchema.retiredKeys["sidebar.textSize"] != nil)
    }

    /// The sidebar follows Density alone: an old value no longer grows it, and says nothing (a retired key).
    @Test(arguments: ["default", "large", "larger", "huge"])
    func aFileThatStillSetsItKeepsTheDensitysSize(raw: String) {
        let parsed = snapshot(.string(raw))
        #expect(parsed.sidebarSections.textSize == .standard)
        #expect(!parsed.diagnostics.contains { $0.path == "sidebar.textSize" })
        #expect(parsed.retiredKeys.contains("sidebar.textSize"))
    }

    /// Large added a point of text, Larger two: one and two Density steps, at most Spacious. A custom density
    /// keeps its own sizes.
    @Test func theNearestDensityToTheOldSize() {
        typealias M = SidebarTextSizeMigration
        #expect(M.density(old: .string("default"), density: nil) == nil)
        #expect(M.density(old: .string("large"), density: nil) == DensityPreset(rawValue: "comfortable"))
        #expect(M.density(old: .string("larger"), density: nil) == DensityPreset(rawValue: "spacious"))
        #expect(M.density(old: .string("large"), density: .string("compact")) == DensityPreset(rawValue: "cozy"))
        #expect(M.density(old: .string("larger"), density: .string("ultraCompact")) == DensityPreset(rawValue: "cozy"))
        #expect(M.density(old: .string("larger"), density: .string("comfortable")) == DensityPreset(rawValue: "spacious"))
        #expect(M.density(old: .string("large"), density: .string("spacious")) == nil)
        #expect(M.density(old: .string("large"), density: .string("my-density")) == nil)
        #expect(M.density(old: .string("huge"), density: nil) == nil)
    }

    @Test func launchMovesALargerSizeIntoDensityAndDropsTheKey() async throws {
        let (settings, home) = try controller(["sidebar": ["textSize": "large", "density": "compact"], "appearance": ["density": "compact"]])
        defer { try? FileManager.default.removeItem(at: home) }
        await settings.reload()
        #expect(try await settings.migrateSidebarTextSize())
        let file = try stored(home)
        #expect((file["appearance"] as? [String: Any])?["density"] as? String == "cozy")
        #expect((file["sidebar"] as? [String: Any])?["textSize"] == nil)
        #expect((file["sidebar"] as? [String: Any])?["density"] as? String == "compact", "the sidebar's own density stays")
        #expect(!(try await settings.migrateSidebarTextSize()), "a second launch changes nothing")
    }

    @Test func theDefaultSizeIsDroppedAndDensityIsLeftUnset() async throws {
        let (settings, home) = try controller(["sidebar": ["textSize": "default"]])
        defer { try? FileManager.default.removeItem(at: home) }
        await settings.reload()
        #expect(try await settings.migrateSidebarTextSize())
        let file = try stored(home)
        #expect(file["sidebar"] == nil, "the emptied sidebar object is pruned")
        #expect((file["appearance"] as? [String: Any])?["density"] == nil, "the default look is unchanged")
    }
}
