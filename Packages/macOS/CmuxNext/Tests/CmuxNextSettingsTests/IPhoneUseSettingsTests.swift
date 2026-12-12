@testable import CmuxNextSettings
import CmuxNextActions
import CmuxNextDesign
import Foundation
import Testing

/// cmux iPhone Use's setting (`iphoneUse.mode`, plans/cmux-next/iphone-use.md): Approved Phones by
/// default, every mode read from the file, a bad value warned about and left at the default, and
/// only the person may change it (agent policy `userOnly`, person-only on the Settings page).
@MainActor @Suite(.serialized) struct IPhoneUseSettingsTests {
    private func iphoneUse(_ root: JSONValue) -> CmuxConfigSnapshot {
        CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: [])
    }

    private func controller(_ json: String) throws -> (SettingsController, URL) {
        let home = FileManager.default.temporaryDirectory.appending(path: "cn-iphone-use-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let url = home.appending(path: "cmux-next.json")
        try Data(json.utf8).write(to: url)
        let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: DesignSettings(), fileURL: url,
                                          managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
        return (settings, home)
    }

    @Test func theDefaultIsApprovedPhones() throws {
        #expect(iphoneUse(.object([:])).iphoneUse.mode == .approvedPhones)
        let row = try #require(SettingsSchema.descriptor(for: IPhoneUseSettings.modePath))
        #expect(row.id == "iphoneUse.mode")
        #expect(row.defaultValue == .string("approvedPhones"))
        guard case .choice(let choices) = row.kind else { Issue.record("iphoneUse.mode is a choice row"); return }
        #expect(Set(choices.map(\.value)) == ["fullAccess", "approvedPhones", "askEveryTime", "off"])
    }

    /// iPhone Use is its own feature (the owner, 2026-12-11): its rows are their own group, drawn on their own
    /// Settings page beside Computer Use, and nothing of it is on the Computer Use page.
    @Test func iPhoneUseHasItsOwnSettingsPage() throws {
        for path in [IPhoneUseSettings.modePath] {
            let row = try #require(SettingsSchema.descriptor(for: path))
            #expect(row.group == "iPhone Use", Comment(rawValue: row.id))
        }
        let page = try #require(SettingsPageLayout.specs.first { $0.id == "iphoneUse" })
        #expect(page.symbol == "iphone")
        #expect(page.groups.contains { $0.group == "settings.group.iphoneUse" })
        #expect(page.lead.contains(.iphoneUse))
        let computerUse = try #require(SettingsPageLayout.specs.first { $0.id == "computerUse" })
        #expect(!computerUse.lead.contains(.iphoneUse))
        #expect(!computerUse.groups.flatMap(\.keys).contains { $0.hasPrefix("iphoneUse.") })
        let order = SettingsPageLayout.specs.map(\.id)
        let cu = try #require(order.firstIndex(of: "computerUse")), ip = try #require(order.firstIndex(of: "iphoneUse"))
        #expect(ip == cu + 1, "beside Computer Use in the sidebar")
    }

    @Test(arguments: IPhoneUseMode.allCases)
    func aModeInTheFileApplies(_ mode: IPhoneUseMode) {
        let snapshot = iphoneUse(.object(["iphoneUse": .object(["mode": .string(mode.rawValue)])]))
        #expect(snapshot.iphoneUse.mode == mode)
        #expect(!snapshot.diagnostics.contains { $0.path.hasPrefix("iphoneUse") })
    }

    @Test func anUnknownModeWarnsAndKeepsTheDefault() {
        let snapshot = iphoneUse(.object(["iphoneUse": .object(["mode": .string("lookOnly")])]))
        #expect(snapshot.iphoneUse.mode == .approvedPhones)
        #expect(snapshot.diagnostics.contains { $0.path == "iphoneUse.mode" })
    }

    /// The Rust policy (cmux-phone-core `iphone_use_decide`) takes the raw values.
    @Test func theRawValuesAreThePolicys() {
        #expect(Set(IPhoneUseMode.allCases.map(\.rawValue)) == ["fullAccess", "approvedPhones", "askEveryTime", "off"])
    }

    /// No agent, CLI or MCP caller may change iphoneUse.mode; the person may, and only by their own input on the page.
    @Test func theModeIsTheUsersAlone() async throws {
        let keys = SettingsSchema.all.filter { $0.path == IPhoneUseSettings.modePath }
        #expect(keys.map(\.id) == ["iphoneUse.mode"])
        #expect(ComputerUseSettings.isPersonOnly(IPhoneUseSettings.modePath))
        #expect(!ComputerUseSettings.isPersonOnly(["mobile", "allowIPhoneConnections"]))
        let (settings, home) = try controller("{}")
        defer { try? FileManager.default.removeItem(at: home) }
        await settings.reload()
        for row in keys {
            #expect(SettingsSchema.agentRefusedKeys[row.id] == .userOnly, Comment(rawValue: row.id))
            #expect(!SettingsSchema.agentSettableKeys.contains(row.id))
            await #expect(throws: SettingUserOnly.self) { try await settings.setSetting(row, to: .string("fullAccess"), by: .caller("mcp")) }
        }
        try await settings.setSetting(at: IPhoneUseSettings.modePath, to: .string("off"), by: .user)
        await settings.reload()
        #expect(settings.snapshot.iphoneUse.mode == .off)
    }

    /// There is nothing to choose: Bluetooth is iPhone Use's only way (the owner, 2026-12-11), so no driver setting.
    @Test func thereIsNoDriverSetting() {
        #expect(SettingsSchema.descriptor(for: ["iphoneUse", "driver"]) == nil)
        #expect(SettingsSchema.all.filter { $0.path.first == "iphoneUse" }.map(\.id) == ["iphoneUse.mode"])
    }
}
