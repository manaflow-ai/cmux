@testable import CmuxNextSettings
import Foundation
import Testing

/// `browser.learnedWebKitSites`: hosts whose protected media failed in a Chromium tab open in WebKit
/// next time, under the person's `browser.siteEngines`.
struct BrowserLearnedWebKitSitesTests {
    private func snapshot(_ browser: [String: JSONValue]) -> CmuxConfigSnapshot {
        CmuxConfigSnapshot.parse(.object(["browser": .object(browser)]), validDensities: [], validMetrics: [])
    }

    @Test func aLearnedHostOpensInWebKitWithItsSubdomains() {
        let rules = BrowserSiteEngines.fallback.learning(["tidal.com"])
        #expect(rules.engine(for: URL(string: "https://listen.tidal.com/album/1")) == .webkit)
        #expect(rules.engine(for: URL(string: "https://tidal.com/")) == .webkit)
        #expect(rules.engine(for: URL(string: "https://www.youtube.com/watch?v=1")) == nil)
        #expect(rules.engine(for: URL(string: "https://open.spotify.com/")) == .webkit)
    }

    @Test func thePersonsChromiumRuleWinsOverALearnedHost() {
        let rules = BrowserSiteEngines(rules: ["example.com": .chromium]).learning(["listen.example.com", "other.org"])
        #expect(rules.engine(for: URL(string: "https://listen.example.com/")) == .chromium)
        #expect(rules.engine(for: URL(string: "https://other.org/")) == .webkit)
        #expect(BrowserSiteEngines.fallback.learning([]) == .fallback)
    }

    @Test(arguments: [("Listen.Tidal.com", "listen.tidal.com"), ("https://www.deezer.com/", "www.deezer.com"),
                      ("*.example.org.", "example.org")])
    func aLearnedEntryIsAHost(_ raw: String, _ host: String) {
        #expect(BrowserSiteEngines.learnedPattern(raw) == host)
    }

    @Test(arguments: ["", "  ", "example.com/path", "a b.com"])
    func aLearnedEntryThatNamesNoHostIsLeftOut(_ raw: String) {
        #expect(BrowserSiteEngines.learnedPattern(raw) == nil)
    }

    @Test func theSnapshotReadsTheListAndSaysWhatItLeftOut() {
        #expect(snapshot([:]).browserSiteEngines.learned == [])
        let read = snapshot(["learnedWebKitSites": .array([.string("Tidal.com"), .string("tidal.com"), .number(3), .string("x.com/y")])])
        #expect(read.browserSiteEngines.learned == ["tidal.com"])
        #expect(read.diagnostics.filter { $0.path == "browser.learnedWebKitSites" }.count == 2)
        let wrong = snapshot(["learnedWebKitSites": .string("tidal.com")])
        #expect(wrong.browserSiteEngines.learned == [])
        #expect(wrong.diagnostics.contains { $0.path == "browser.learnedWebKitSites" })
    }
}
