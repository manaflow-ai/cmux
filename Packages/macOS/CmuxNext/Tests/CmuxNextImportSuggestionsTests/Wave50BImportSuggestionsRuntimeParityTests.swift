import CmuxNextBrowserImport
import Foundation
import Testing
@testable import CmuxNextImportSuggestions

@Suite("Wave50BImportSuggestionsRuntimeParityTests")
struct Wave50BImportSuggestionsRuntimeParityTests {
    private static func refIsPublicSuffix(_ host: String) -> Bool {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard let last = labels.last else { return true }
        if last.allSatisfy(\.isNumber) { return true }
        if labels.count == 2, last.count == 2, ImportRequest.countrySecondLevels.contains(String(labels[0])) { return true }
        return ImportRequest.sharedHostingSuffixes.contains(host)
    }

    private static func refSite(_ text: String) -> String? {
        var host = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.contains("://"), let parsed = URL(string: host)?.host { host = parsed }
        if host.hasPrefix(".") { host.removeFirst() }
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789.-")
        guard host.count <= 253, host.contains("."), !host.hasPrefix("-"), !host.hasSuffix("."),
              !host.contains(".."), host.allSatisfy(allowed.contains), !refIsPublicSuffix(host) else { return nil }
        return host
    }

    private static func refHides(stored: String, now: String) -> Bool {
        let then = stored.split(separator: "|", omittingEmptySubsequences: false)
        let cur = now.split(separator: "|", omittingEmptySubsequences: false)
        guard then.count >= 2, cur.count >= 2, then.prefix(2) == cur.prefix(2) else { return false }
        return Set(cur.dropFirst(2)).isSubset(of: Set(then.dropFirst(2)))
    }

    @Test func siteAndPublicSuffixMatchReferenceAcrossValidInvalidURLAndBoundaries() {
        var samples: [String] = [
            "", "   ", "localhost", "github.com", "  GitHub.COM \n", ".example.com", "..example.com",
            "-bad.com", "bad-.com", "a..b.com", "bad.com.", "https://Sub.Example.COM/path?q=1",
            "HTTP://GITHUB.IO/user", "https://my-app.github.io/login", "127.0.0.1", "192.168.0.1",
            "a.123", "a.b.123", "co.uk", "CO.UK", "bbc.co.uk", "foo.com.au", "com.au", "info.uk",
            "biz.de", "zz.uk", "sub.vercel.app", "vercel.app", "café.com", "\u{00A0}github.com\u{00A0}",
            String(repeating: "a", count: 249) + ".com", // 253
            String(repeating: "a", count: 250) + ".com", // 254
            "bad_host.com", "a/b.com", "://invalid",
        ]
        for sld in ImportRequest.countrySecondLevels { samples.append("\(sld).uk") }
        for suffix in ImportRequest.sharedHostingSuffixes {
            samples.append(suffix)
            samples.append("app.\(suffix)")
        }
        for sample in samples {
            #expect(ImportRequest.site(sample) == Self.refSite(sample), "mismatch for \(sample)")
        }
        for host in ["", ".", "a.", "127.0.0.1", "co.uk", "bbc.co.uk", "github.io", "me.github.io", "example.com", "foo.12"] {
            #expect(ImportRequest.isPublicSuffix(host) == Self.refIsPublicSuffix(host), "suffix mismatch for \(host)")
        }
    }

    @Test func hidesMatchesReferenceAcrossExactSubsetSupersetAndMalformedFingerprints() {
        let pairs: [(String, ImportFinding)] = [
            ("browser.chrome|ready|Default=bookmarks|Default=history",
             ImportFinding(id: "browser.chrome", kind: .browser, name: "Chrome",
                           profiles: [.init(directoryName: "Default", kinds: [.history, .bookmarks])])),
            ("browser.chrome|ready|Default=bookmarks|Default=cookies|Default=history",
             ImportFinding(id: "browser.chrome", kind: .browser, name: "Chrome",
                           profiles: [.init(directoryName: "Default", kinds: [.history])])),
            ("browser.chrome|ready|Default=history",
             ImportFinding(id: "browser.chrome", kind: .browser, name: "Chrome",
                           profiles: [.init(directoryName: "Default", kinds: [.history, .cookies])])),
            ("browser.chrome|needsFullDiskAccess|Default=history",
             ImportFinding(id: "browser.chrome", kind: .browser, name: "Chrome",
                           profiles: [.init(directoryName: "Default", kinds: [.history])], access: .ready)),
            ("browser.chrome|ready",
             ImportFinding(id: "browser.chrome", kind: .browser, name: "Chrome", profiles: [])),
            ("browser.chrome|ready",
             ImportFinding(id: "browser.chrome", kind: .browser, name: "Chrome",
                           profiles: [.init(directoryName: "Default", kinds: [.history])])),
            ("malformed-no-pipe",
             ImportFinding(id: "browser.chrome", kind: .browser, name: "Chrome", profiles: [])),
            ("agents.claudeCode|ready",
             ImportFinding(id: "agents.claudeCode", kind: .claudeCode, name: "Claude Code")),
        ]
        for (stored, finding) in pairs {
            var state = ImportSuggestionState()
            state.dismissed[finding.id] = stored
            #expect(state.hides(finding) == Self.refHides(stored: stored, now: finding.fingerprint))
        }
    }

    @Test func findingKindsAndITermHexMatchReference() {
        let finding = ImportFinding(
            id: "browser.chrome", kind: .browser, name: "Chrome",
            profiles: [
                .init(directoryName: "Profile 2", kinds: [.cookies, .bookmarks]),
                .init(directoryName: "Default", kinds: [.history, .cookies, .searchEngines]),
            ]
        )
        #expect(finding.kinds == [.history, .bookmarks, .cookies, .searchEngines])
        #expect(finding.fingerprint == "browser.chrome|ready|Default=cookies|Default=history|Default=searchEngines|Profile 2=bookmarks|Profile 2=cookies")

        let channels: [(Double, Double, Double)] = [
            (0, 0, 0), (1, 1, 1), (-0.5, 0.5, 1.5), (0.123, 0.456, 0.789), (1.0 / 255.0, 15.0 / 255.0, 16.0 / 255.0),
        ]
        for (r, g, b) in channels {
            let dict: [String: Any] = ["Red Component": r, "Green Component": g, "Blue Component": b]
            let ri = Int((min(max(r, 0), 1) * 255).rounded())
            let gi = Int((min(max(g, 0), 1) * 255).rounded())
            let bi = Int((min(max(b, 0), 1) * 255).rounded())
            #expect(ITermProfiles.hex(dict) == String(format: "#%02x%02x%02x", ri, gi, bi))
        }
        #expect(ITermProfiles.hex(["Red Component": Double.nan, "Green Component": 0.0, "Blue Component": 0.0]) == nil)
        #expect(ITermProfiles.hex(["Red Component": Double.infinity, "Green Component": 0.0, "Blue Component": 0.0]) == nil)

        let bookmark: [String: Any] = [
            "Ansi 0 Color": ["Red Component": 0.0, "Green Component": 0.0, "Blue Component": 0.0],
            "Ansi 15 Color (Dark)": ["Red Component": 1.0, "Green Component": 1.0, "Blue Component": 1.0],
            "Background Color (Dark)": ["Red Component": 0.1, "Green Component": 0.2, "Blue Component": 0.3],
            "Foreground Color": ["Red Component": 0.9, "Green Component": 0.9, "Blue Component": 0.9],
        ]
        #expect(ITermProfiles.themeLines(bookmark) == [
            "palette = 0=#000000",
            "palette = 15=#ffffff",
            "background = #1a334d",
            "foreground = #e6e6e6",
        ])
    }
}
