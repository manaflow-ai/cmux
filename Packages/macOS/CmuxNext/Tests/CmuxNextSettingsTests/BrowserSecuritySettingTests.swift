import CmuxNextSettings
import Testing

struct BrowserSecuritySettingTests {
    private static func parse(_ members: [String: JSONValue]) -> CmuxConfigSnapshot {
        CmuxConfigSnapshot.parse(.object(["browser": .object(members)]), validDensities: [], validMetrics: [])
    }

    @Test func defaultsWhenUnset() {
        let snapshot = CmuxConfigSnapshot.parse(.object([:]), validDensities: [], validMetrics: [])
        #expect(snapshot.browserSecurity == BrowserSecuritySetting(safeBrowsing: true, httpsFirst: .balanced))
        #expect(snapshot.diagnostics.isEmpty)
    }

    @Test func parsesValidSecuritySettings() {
        let strictOff = Self.parse(["safeBrowsing": .bool(false), "httpsFirst": .string("strict")])
        #expect(strictOff.browserSecurity.safeBrowsing == false)
        #expect(strictOff.browserSecurity.httpsFirst == .strict)
        #expect(strictOff.diagnostics.isEmpty)

        let off = Self.parse(["safeBrowsing": .bool(true), "httpsFirst": .string("off")])
        #expect(off.browserSecurity.safeBrowsing == true)
        #expect(off.browserSecurity.httpsFirst == .off)
        #expect(off.diagnostics.isEmpty)
    }

    @Test func invalidValuesKeepDefaultsAndReportDiagnostics() {
        let bad = Self.parse(["safeBrowsing": .string("yes"), "httpsFirst": .string("always")])
        #expect(bad.browserSecurity.safeBrowsing == true)
        #expect(bad.browserSecurity.httpsFirst == .balanced)
        #expect(bad.diagnostics.contains { $0.path == "browser.safeBrowsing" })
        #expect(bad.diagnostics.contains { $0.path == "browser.httpsFirst" })
    }

    @Test func rowsExistInSettingsSchema() throws {
        let sb = try #require(SettingsSchema.descriptor(for: ["browser", "safeBrowsing"]))
        let hf = try #require(SettingsSchema.descriptor(for: ["browser", "httpsFirst"]))
        #expect(sb.kind == .toggle)
        if case .choice(let choices) = hf.kind {
            #expect(choices.map(\.value) == ["balanced", "strict", "off"])
        } else {
            Issue.record("expected .choice for browser.httpsFirst, got \(hf.kind)")
        }
    }
}
