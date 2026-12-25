import CmuxNextSettings
import Testing

@Suite struct ChiefZoomSettingTests {
    @Test func defaultsToActualSize() {
        let snapshot = CmuxConfigSnapshot.parse(.object([:]), validDensities: [], validMetrics: [])
        #expect(snapshot.chiefZoom == ChiefZoomSetting.fallback)
    }

    @Test func parsesAndClampsChiefZoom() {
        let root: JSONValue = .object([
            "home": .object(["chiefZoom": .number(1.4)]),
            "agentPane": .object(["zoom": .number(0.8)]),
        ])
        let snapshot = CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: [])
        #expect(snapshot.chiefZoom == 1.4)
        #expect(snapshot.agentPaneZoom == 0.8)

        let outOfRange: JSONValue = .object(["home": .object(["chiefZoom": .number(5)])])
        let clamped = CmuxConfigSnapshot.parse(outOfRange, validDensities: [], validMetrics: [])
        #expect(clamped.chiefZoom == ChiefZoomSetting.range.upperBound)
    }
}
