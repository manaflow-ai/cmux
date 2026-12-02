import AppKit
@testable import CmuxNextBrowser
import Foundation
import Testing

/// The Extensions bubble reads what an extension's manifest lets it do on the current site.
@MainActor @Suite struct ExtensionsMenuSiteAccessTests {
    static let youtube = URL(string: "https://www.youtube.com/watch?v=1")

    static func facts(_ json: String) throws -> ExtensionManifestFacts {
        try #require(ExtensionManifestFacts(json: Data(json.utf8)))
    }

    @Test func aManifestGivesItsSitesClickAccessAndSidePanel() throws {
        let facts = try Self.facts("""
        {
          // Chromium reads manifests with comments and trailing commas.
          "manifest_version": 3,
          "permissions": ["storage", "activeTab", "sidePanel"],
          "host_permissions": ["https://*.youtube.com/*"],
          "content_scripts": [{"matches": ["https://example.com/*", "https://*.youtube.com/*"], "js": ["a.js"]}],
          "side_panel": {"default_path": "panel.html"},
          "action": {"default_title": "Open"},
        }
        """)
        #expect(facts.hostPatterns == ["https://*.youtube.com/*", "https://example.com/*"])
        #expect(facts.activeTab)
        #expect(facts.sidePanel)
        #expect(!facts.actionPopup)
    }

    @Test func anMV2ManifestNamesItsSitesInPermissions() throws {
        let facts = try Self.facts("""
        {"manifest_version": 2, "permissions": ["tabs", "<all_urls>"], "browser_action": {"default_popup": "p.html"}}
        """)
        #expect(facts.hostPatterns == ["<all_urls>"])
        #expect(facts.actionPopup)
        #expect(ExtensionSiteAccess(facts, url: Self.youtube) == .allSites)
    }

    @Test func accessFollowsTheSite() {
        let some = ExtensionManifestFacts(hostPatterns: ["https://*.youtube.com/*"], activeTab: true)
        #expect(ExtensionSiteAccess(some, url: Self.youtube) == .thisSite)
        #expect(ExtensionSiteAccess(some, url: URL(string: "https://youtube.com/")) == .thisSite)
        #expect(ExtensionSiteAccess(some, url: URL(string: "https://notyoutube.com/")) == .whenClicked)
        #expect(ExtensionSiteAccess(some, url: URL(string: "http://www.youtube.com/")) == .whenClicked, "the pattern is https only")
        #expect(ExtensionSiteAccess(ExtensionManifestFacts(hostPatterns: ["*://*/*"]), url: nil) == .allSites)
        #expect(ExtensionSiteAccess(ExtensionManifestFacts(hostPatterns: ["https://example.com:8080/*"]),
                                    url: URL(string: "https://example.com/a")) == .thisSite)
        #expect(ExtensionSiteAccess(ExtensionManifestFacts(), url: Self.youtube) == .none)
        #expect(ExtensionSiteAccess(nil, url: Self.youtube) == .unknown, "an unread manifest claims nothing")
        #expect(ExtensionSiteAccess(some, url: URL(string: "chrome://extensions/")) == .whenClicked)
    }
}
