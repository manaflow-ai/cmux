@testable import CmuxNextMobileHost
import CmuxNextBrowser
import CmuxNextMobile
import Foundation
import Testing

@MainActor
struct MobileSiteDataExporterTests {
    let url = "https://example.com/app"

    func page() -> MockBrowserTab {
        let page = MockBrowserEngine().makeMockTab(BrowserTabConfiguration())
        page.load(URL(string: url)!)
        page.evaluationResult = .object([
            "url": .string(url), "origin": .string("https://example.com"),
            "items": .array([.array([.string("theme"), .string("dark")])]),
        ])
        return page
    }

    var request: MobileHostSiteDataRequest {
        .init(request: 1, surface: 2, site: "example.com", url: url)
    }

    func makeExporter(page: MockBrowserTab, incognito: Bool, agentsProfile: Bool,
                      isCurrent: @escaping () -> Bool, readCookies: @escaping () async throws -> [BrowserCookie],
                      afterEvaluation: @escaping () -> Void = {}) throws -> MobileSiteDataExporter {
        let model = NSObject()
        return try MobileSiteDataExporter(model: model, currentModel: { isCurrent() ? model : nil },
            page: { _ in page }, identity: { $0 },
            snapshot: { _, page in .init(profileID: BrowserProfileRecord.wireID(for: page.profileID), incognito: incognito, agentsProfile: agentsProfile,
                url: page.state.url?.absoluteString, navigation: page.state.activeNavigation?.rawValue, isLoading: page.state.isLoading,
                commits: page.state.commits) },
            readCookies: { _ in try await readCookies() },
            evaluate: { page, script, world, gesture in
                #expect(world == .isolated)
                #expect(gesture == .cmux)
                let result = try await page.evaluate(script, world: world, gesture: gesture)
                afterEvaluation()
                return result
            })
    }

    @Test func incognitoNeverReadsTheStore() async throws {
        for agents in [false, true] {
            var read = false
            let exporter = try makeExporter(page: page(), incognito: true, agentsProfile: agents,
                isCurrent: { true }, readCookies: { read = true; return [] })
            await #expect(throws: MobileSiteDataExportError.privateProfile) { try await exporter.read(request) }
            #expect(!read)
        }
    }

    /// T45 (Aziz, 2026-12-06: "everything should be allowed by default"): a tab in the Agents profile opens on the
    /// phone with its cookies and site storage like any other tab; it used to be refused as a private profile.
    @Test func theAgentsProfileExportsLikeAnyOther() async throws {
        let cookie = BrowserCookie(name: "session", value: "s1", domain: ".example.com", path: "/", expires: nil, secure: true, httpOnly: true)
        let exporter = try makeExporter(page: page(), incognito: false, agentsProfile: true,
            isCurrent: { true }, readCookies: { [cookie] })
        let result = try await exporter.read(request)
        #expect(result.agentsProfile)
        #expect(!result.incognito)
        #expect(result.cookies.map(\.value) == ["s1"])
        #expect(result.localStorage.first?.items == [["theme", "dark"]])
    }

    /// The mock's reload completes at once, as a fast reload can between two samples: URL, active navigation (nil)
    /// and isLoading read as before, and only the document count moves. Before `commits` was in the snapshot, both
    /// same-URL reload tests below returned the export (red on feat-cmux-next since #58953).
    @Test func aCompletedSameURLReloadMovesOnlyTheDocumentCount() {
        let page = page()
        let before = page.state
        page.reload()
        #expect(page.state.url == before.url)
        #expect(page.state.activeNavigation == nil && before.activeNavigation == nil)
        #expect(page.state.isLoading == before.isLoading)
        #expect(page.state.commits == before.commits + 1)
    }

    @Test func sameURLReloadDuringCookieReadDiscardsTheExport() async throws {
        let page = page()
        let exporter = try makeExporter(page: page, incognito: false, agentsProfile: false,
            isCurrent: { true }, readCookies: { page.reload(); return [] })
        await #expect(throws: MobileSiteDataExportError.pageChanged) { try await exporter.read(request) }
    }

    @Test func replacedPageCannotReturnCookies() async throws {
        var current = true
        let exporter = try makeExporter(page: page(), incognito: false, agentsProfile: false,
            isCurrent: { current }, readCookies: { current = false; return [] })
        await #expect(throws: MobileSiteDataExportError.pageChanged) { try await exporter.read(request) }
    }

    @Test func replacementEngineForTheSameModelDiscardsTheExport() async throws {
        let model = NSObject()
        var currentPage = page()
        let original = currentPage
        let exporter = try MobileSiteDataExporter(model: model, currentModel: { model },
            page: { _ in currentPage }, identity: { $0 },
            snapshot: { _, page in .init(profileID: BrowserProfileRecord.wireID(for: page.profileID), incognito: false, agentsProfile: false,
                url: page.state.url?.absoluteString, navigation: page.state.activeNavigation?.rawValue, isLoading: page.state.isLoading,
                commits: page.state.commits) },
            readCookies: { _ in currentPage = self.page(); return [] },
            evaluate: { try await $0.evaluate($1, world: $2, gesture: $3) })
        await #expect(throws: MobileSiteDataExportError.pageChanged) { try await exporter.read(request) }
        #expect(currentPage !== original)
    }

    @Test func sameURLReloadDuringStorageReadDiscardsTheExport() async throws {
        let page = page()
        let exporter = try makeExporter(page: page, incognito: false, agentsProfile: false,
            isCurrent: { true }, readCookies: { [] }, afterEvaluation: { page.reload() })
        await #expect(throws: MobileSiteDataExportError.pageChanged) { try await exporter.read(request) }
    }

    @Test func exportsSessionCookieAttributesAndStorage() async throws {
        let cookie = BrowserCookie(name: "session", value: "private", domain: ".example.com", path: "/",
            expires: nil, secure: true, httpOnly: true, sameSite: "Strict")
        let exporter = try makeExporter(page: page(), incognito: false, agentsProfile: false,
            isCurrent: { true }, readCookies: { [cookie] })
        let result = try await exporter.read(request)
        #expect(result.cookies.count == 1)
        #expect(result.cookies.first?.sameSite == "strict")
        #expect(result.cookies.first?.expiresMS == nil)
        #expect(result.cookies.first?.httpOnly == true)
        #expect(result.localStorage.first?.items == [["theme", "dark"]])
    }

    @Test func unrelatedProfileCookiesNeverEnterTheControlLine() async throws {
        let cookies = [".example.com", "sub.example.com", "notexample.com", "example.com.other.test"].map {
            BrowserCookie(name: "session", value: "private", domain: $0, path: "/",
                expires: nil, secure: true, httpOnly: true)
        }
        let exporter = try makeExporter(page: page(), incognito: false, agentsProfile: false,
            isCurrent: { true }, readCookies: { cookies })
        let result = try await exporter.read(request)
        #expect(result.cookies.map(\.domain) == [".example.com", "sub.example.com"])
    }

    @Test func mismatchedScriptURLDiscardsTheExport() async throws {
        let page = page()
        page.evaluationResult = .object(["url": .string("https://other.test/"),
            "origin": .string("https://other.test"), "items": .array([])])
        let exporter = try makeExporter(page: page, incognito: false, agentsProfile: false,
            isCurrent: { true }, readCookies: { [] })
        await #expect(throws: MobileSiteDataExportError.unavailable) { try await exporter.read(request) }
    }

    @Test func domainMatchesSiteAndOfflineOwnerParity() {
        func refMatch(_ rawDomain: String, site: String) -> Bool {
            let domain = rawDomain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            return domain == site || domain.hasSuffix("." + site)
        }
        for site in ["example.com", "caf\u{00E9}.test", ""] {
            for dom in ["", ".", "..", "example.com", ".EXAMPLE.COM.", "sub.example.com",
                        "..sub.EXAMPLE.com..", "notexample.com", "sub.CAF\u{00C9}.test"] {
                #expect(MobileSiteDataExporter.domainMatchesSite(dom, site: site) == refMatch(dom, site: site),
                        "dom=\(dom) site=\(site)")
            }
        }
        for key in ["", "\u{0}", "\u{0}team", "user\u{0}team", "user_only", "u\u{0}t\u{0}extra", "caf\u{00E9}\u{0}t"] {
            let expected = key.split(separator: "\u{0}", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init).flatMap { $0.isEmpty ? nil : $0 }
            #expect(IPhoneHostOffline.owner(of: key) == expected, "key=\(key)")
        }
    }
}
