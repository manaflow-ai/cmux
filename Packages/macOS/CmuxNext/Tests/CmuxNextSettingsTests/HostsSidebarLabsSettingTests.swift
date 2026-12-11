import CmuxNextSettings
import Foundation
import Testing

/// `labs.hostsSidebar` keeps the Hosts projection opt-in until the person enables the Rex-style
/// sidebar surface. The parser and Settings row must agree on the same default and path.
struct HostsSidebarLabsSettingTests {
    @Test func offByDefault() throws {
        let snapshot = CmuxConfigSnapshot.parse(.object([:]), validDensities: [], validMetrics: [])
        #expect(snapshot.hostsSidebar == false)
        let row = try #require(SettingsSchema.descriptor(for: CmuxConfigSnapshot.hostsSidebarPath))
        #expect(row.defaultValue == .bool(false))
        #expect(row.kind == .toggle)
        #expect(SettingsSchema.agentSettable(row) == false)
    }

    /// The session daemon reads defaults from the exported schema, not the Swift parser. #80665 put the
    /// source back to off but left the export on, so every nightly showed leases and Hosts in the
    /// sidebar (Lawrence 2026-12-11). Every place that states this default must say off.
    @Test func everyExportTheDaemonOrMDMReadsSaysOff() throws {
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func defaults(_ path: String) throws -> [Any] {
            var found: [Any] = []
            func walk(_ value: Any) {
                if let object = value as? [String: Any] {
                    if object["key"] as? String == "labs.hostsSidebar", let value = object["default"] { found.append(value) }
                    if let row = object["labs.hostsSidebar"] as? [String: Any], let value = row["default"] { found.append(value) }
                    object.values.forEach(walk)
                } else if let array = value as? [Any] { array.forEach(walk) }
            }
            walk(try JSONSerialization.jsonObject(with: Data(contentsOf: repo.appending(path: path))))
            return found
        }
        for path in ["schemas/settings/settings-schema.json", "schemas/settings/source/labs.json", "docs/mdm/com.manaflow.cmux.json"] {
            let found = try defaults(path)
            #expect(!found.isEmpty, "\(path) states no default")
            #expect(found.allSatisfy { ($0 as? Bool) == false }, "\(path): \(found)")
        }
    }

    @Test func cmuxJSONTurnsItOn() {
        let root: JSONValue = ["labs": ["hostsSidebar": true]]
        #expect(CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: []).hostsSidebar)
    }

    @Test func aValueThatIsNotABoolStaysOffWithADiagnostic() {
        let root: JSONValue = ["labs": ["hostsSidebar": "yes"]]
        let snapshot = CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: [])
        #expect(snapshot.hostsSidebar == false)
        #expect(snapshot.diagnostics.contains { $0.path == "labs.hostsSidebar" })
    }
}
