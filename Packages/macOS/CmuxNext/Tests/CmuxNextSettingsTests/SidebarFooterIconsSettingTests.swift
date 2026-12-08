import CmuxNextDesign
import CmuxNextSettings
import Testing

/// `sidebar.footerIcons` and `sidebar.folderHeader.badge` (customize-app-profiles, the t3-code look's foot row and
/// project badges): both off unless a config turns them on, so the stock sidebar is unchanged.
struct SidebarFooterIconsSettingTests {
    private func snapshot(_ sidebar: [String: JSONValue]) -> CmuxConfigSnapshot {
        CmuxConfigSnapshot.parse(.object(["sidebar": .object(sidebar)]), validDensities: [], validMetrics: [])
    }

    @Test func bothAreOffByDefault() {
        let parsed = snapshot([:])
        #expect(!parsed.sidebarSections.footerIcons)
        #expect(!parsed.sidebarSections.folderHeaderBadge)
    }

    @Test func aConfigTurnsEachOn() {
        let parsed = snapshot(["footerIcons": .bool(true), "folderHeader": .object(["badge": .bool(true)])])
        #expect(parsed.sidebarSections.footerIcons)
        #expect(parsed.sidebarSections.folderHeaderBadge)
    }

    @Test func aNonBooleanIsReportedAndStaysOff() {
        let parsed = snapshot(["footerIcons": .string("yes")])
        #expect(!parsed.sidebarSections.footerIcons)
        #expect(parsed.diagnostics.contains { $0.path == "sidebar.footerIcons" })
    }
}
