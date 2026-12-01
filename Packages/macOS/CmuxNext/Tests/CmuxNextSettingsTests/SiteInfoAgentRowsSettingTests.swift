@testable import CmuxNextSettings
import Testing

/// `browser.siteInfo.agentRows` (RFD 0125 D9): "Agents on this site" stays off until cmux.json turns it on (UI hold).
struct SiteInfoAgentRowsSettingTests {
    private static func snapshot(_ root: JSONValue) -> CmuxConfigSnapshot {
        CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: [])
    }

    @Test func offWhenUnset() {
        #expect(!Self.snapshot(.object([:])).browserSiteInfoAgentRows)
        #expect(!SiteInfoAgentRowsSetting.fallback)
    }

    @Test func onWhenTrue() {
        let on = Self.snapshot(.object(["browser": .object(["siteInfo": .object(["agentRows": .bool(true)])])]))
        #expect(on.browserSiteInfoAgentRows)
        #expect(on.diagnostics.isEmpty)
    }

    @Test func aNonBoolIsOffWithADiagnostic() {
        let bad = Self.snapshot(.object(["browser": .object(["siteInfo": .object(["agentRows": .string("yes")])])]))
        #expect(!bad.browserSiteInfoAgentRows)
        #expect(bad.diagnostics.contains { $0.path == "browser.siteInfo.agentRows" })
    }
}
