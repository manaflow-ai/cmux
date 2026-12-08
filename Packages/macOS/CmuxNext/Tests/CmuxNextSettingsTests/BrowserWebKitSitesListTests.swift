@testable import CmuxNextSettings
import Foundation
import Testing

/// Settings > Browser > Sites Moved to WebKit lists the `browser.siteEngines` WebKit sites read-only
/// (`BrowserSiteEngines.webKitSites`, the page's `browser_webkit_sites`) above the person's learned
/// sites. The list must be the router's: every site it shows opens in WebKit, and every WebKit rule the
/// router has is shown, here or as a learned row.
struct BrowserWebKitSitesListTests {
    private func snapshot(_ browser: [String: JSONValue]) -> CmuxConfigSnapshot {
        CmuxConfigSnapshot.parse(.object(["browser": .object(browser)]), validDensities: [], validMetrics: [])
    }

    /// The URL a pattern names: `spotify.com` is https://spotify.com/, `amazon.com/gp/video` its path.
    private func url(_ pattern: String) -> URL? {
        URL(string: "https://\(pattern)\(pattern.contains("/") ? "" : "/")")
    }

    /// The shown list against the rules the router picks by (`BrowserDRMFallback.learned` merges the
    /// learned hosts the same way: `read.learning(read.learned)`).
    private func expectShownListIsTheRouters(_ read: BrowserSiteEngines, sourceLocation: SourceLocation = #_sourceLocation) {
        let routing = read.learning(read.learned)
        let shown = read.webKitSites.map(\.pattern)
        for pattern in shown {
            #expect(routing.engine(for: url(pattern)) == .webkit, "\(pattern) is listed but does not open in WebKit", sourceLocation: sourceLocation)
        }
        for (pattern, engine) in routing.rules where engine == .webkit {
            #expect(shown.contains(pattern) || read.learned.contains(pattern),
                    "\(pattern) opens in WebKit but Settings does not list it", sourceLocation: sourceLocation)
        }
    }

    @Test func theDefaultsAreListedAsBuiltInWithSpotify() throws {
        let read = snapshot([:]).browserSiteEngines
        let sites = read.webKitSites
        #expect(sites.allSatisfy { $0.builtIn })
        #expect(sites.map(\.pattern) == BrowserSiteEngines.fallback.rules.filter { $0.value == .webkit }.keys.sorted())
        #expect(sites.contains(BrowserSiteEngines.WebKitSite(pattern: "spotify.com", builtIn: true)))
        #expect(read.engine(for: URL(string: "https://open.spotify.com/")) == .webkit)
        expectShownListIsTheRouters(read)
    }

    @Test func learnedSitesStayThePersonsRowsUnderTheBuiltIns() {
        let read = snapshot(["learnedWebKitSites": .array([.string("listen.tidal.com"), .string("netflix.com")])]).browserSiteEngines
        let shown = read.webKitSites.map(\.pattern)
        #expect(!shown.contains("listen.tidal.com"))
        // A default stays listed even when a learned host names it too: removing the learned row
        // leaves it in WebKit, as the router does.
        #expect(shown.contains("netflix.com"))
        expectShownListIsTheRouters(read)
    }

    @Test func thePersonsOwnRulesReplaceTheDefaultsAndAreNotBuiltIn() {
        let read = snapshot(["siteEngines": .object([
            "spotify.com": .string("webkit"), "example.com": .string("webkit"), "netflix.com": .string("chromium"),
        ])]).browserSiteEngines
        #expect(read.webKitSites == [
            .init(pattern: "spotify.com", builtIn: true),
            .init(pattern: "example.com", builtIn: false),
        ])
        expectShownListIsTheRouters(read)
    }

    @Test func thePageReadsSiteAndBuiltIn() {
        let json = BrowserSiteEngines(rules: ["spotify.com": .webkit, "a.example": .webkit, "b.example": .chromium]).webKitSitesJSON
        #expect(json == .array([
            .object(["site": .string("spotify.com"), "built_in": .bool(true)]),
            .object(["site": .string("a.example"), "built_in": .bool(false)]),
        ]))
    }
}
