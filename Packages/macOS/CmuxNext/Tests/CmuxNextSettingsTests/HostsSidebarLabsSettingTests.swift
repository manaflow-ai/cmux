import CmuxNextSettings
import Testing

/// `labs.hostsSidebar` exposes the working Hosts projection by default while preserving an explicit
/// opt-out. The parser and Settings row must agree on the same default and path.
struct HostsSidebarLabsSettingTests {
    @Test func onByDefault() throws {
        let snapshot = CmuxConfigSnapshot.parse(.object([:]), validDensities: [], validMetrics: [])
        #expect(snapshot.hostsSidebar)
        let row = try #require(SettingsSchema.descriptor(for: CmuxConfigSnapshot.hostsSidebarPath))
        #expect(row.defaultValue == .bool(true))
        #expect(row.kind == .toggle)
        #expect(SettingsSchema.agentSettable(row) == false)
    }

    @Test func cmuxJSONCanTurnItOff() {
        let root: JSONValue = ["labs": ["hostsSidebar": false]]
        #expect(CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: []).hostsSidebar == false)
    }

    @Test func cmuxJSONTurnsItOn() {
        let root: JSONValue = ["labs": ["hostsSidebar": true]]
        #expect(CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: []).hostsSidebar)
    }

    @Test func aValueThatIsNotABoolStaysOnWithADiagnostic() {
        let root: JSONValue = ["labs": ["hostsSidebar": "yes"]]
        let snapshot = CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: [])
        #expect(snapshot.hostsSidebar)
        #expect(snapshot.diagnostics.contains { $0.path == "labs.hostsSidebar" })
    }
}
