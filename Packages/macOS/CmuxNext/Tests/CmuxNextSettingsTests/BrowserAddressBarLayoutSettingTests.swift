import CmuxNextDesign
import CmuxNextSettings
import Testing

/// `browser.addressBarLayout` (Lucas, 2026-12-04: "a right click to change look of the omnibar as a global setting"):
/// the address field in its own row unless set; "compact" puts it in the tab row (`OmnibarPlacement`).
@MainActor struct BrowserAddressBarLayoutSettingTests {
    static func parse(_ value: JSONValue?) -> CmuxConfigSnapshot {
        let browser: [String: JSONValue] = value.map { ["addressBarLayout": $0] } ?? [:]
        return CmuxConfigSnapshot.parse(.object(["browser": .object(browser)]), validDensities: [], validMetrics: [])
    }

    @Test func separateByDefaultWithASettingsRow() {
        let snapshot = Self.parse(nil)
        let design = DesignSettings()
        design.browserAddressBarLayout = .compact
        SettingsApplier.applyPlacement(snapshot, to: design)
        #expect(design.browserAddressBarLayout == .separate && snapshot.diagnostics.isEmpty)
        let row = SettingsSchema.descriptor(for: ["browser", "addressBarLayout"])
        #expect(row != nil, "a Settings row, which also lists it in the command palette")
        #expect(SettingsSchema.agentSettableKeys.contains("browser.addressBarLayout"), "looks only, like browser.toolbarPosition")
    }

    @Test func compactApplies() {
        let design = DesignSettings()
        SettingsApplier.applyPlacement(Self.parse(.string("compact")), to: design)
        #expect(design.browserAddressBarLayout == .compact)
    }

    @Test func aBadValueKeepsSeparateAndSaysSo() {
        for bad: JSONValue in [.string("tabRow"), .number(1)] {
            let snapshot = Self.parse(bad)
            let design = DesignSettings()
            SettingsApplier.applyPlacement(snapshot, to: design)
            #expect(design.browserAddressBarLayout == .separate)
            #expect(snapshot.diagnostics.contains { $0.path == "browser.addressBarLayout" })
        }
    }
}
