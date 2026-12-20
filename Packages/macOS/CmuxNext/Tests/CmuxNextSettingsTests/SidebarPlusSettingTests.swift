import CmuxNextDesign
import CmuxNextSettings
import Testing

struct SidebarPlusSettingTests {
    private func read(_ sidebar: [String: JSONValue]) -> CmuxConfigSnapshot {
        CmuxConfigSnapshot.parse(.object(["sidebar": .object(sidebar)]), validDensities: [], validMetrics: [])
    }

    @Test func cleanAndInvalidValuesKeepSearch() throws {
        #expect(read([:]).sidebarSections.plus == .off)
        let invalid = read(["plus": .string("unknown")])
        #expect(invalid.sidebarSections.plus == .off)
        #expect(invalid.diagnostics.contains { $0.path == "sidebar.plus" })
        let row = try #require(SettingsSchema.descriptor(for: ["sidebar", "plus"]))
        #expect(row.defaultValue == .string("off"))
        guard case let .choice(options) = row.kind else { Issue.record("Missing picker"); return }
        #expect(options.map(\.value) == ["off", "compact", "full"])
        #expect(SettingsSchema.agentSettableKeys.contains("sidebar.plus"))
    }

    @Test(arguments: SidebarPlusStyle.allCases)
    func storedChoiceRespectsExplicitVisibility(_ choice: SidebarPlusStyle) {
        let stored: [String: JSONValue] = ["plus": .string(choice.rawValue), "showSearchButton": .bool(false)]
        let preferences = read(stored).sidebarSections
        #expect(preferences.plus == choice)
        #expect(!preferences.showSearchButton)
        #expect(read(stored).sidebarSections == preferences)
    }
}
