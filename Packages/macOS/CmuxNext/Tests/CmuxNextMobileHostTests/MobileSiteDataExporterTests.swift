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
                url: page.state.url?.absoluteString, navigation: page.state.activeNavigation?.rawValue,
                documents: page.state.commits, isLoading: page.state.isLoading) },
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
                url: page.state.url?.absoluteString, navigation: page.state.activeNavigation?.rawValue,
                documents: page.state.commits, isLoading: page.state.isLoading) },
            readCookies: { _ in currentPage = self.page(); return [] },
            evaluate: { try await $0.evaluate($1, world: $2, gesture: $3) })
        await #expect(throws: MobileSiteDataExportError.pageChanged) { try await exporter.read(request) }
        #expect(currentPage !== original)
    }

    /// A page that loads (its navigation started, not finished), as the Mac's tab is when the phone asks the moment
    /// the Mac opened it (Always Allow, a page the Open New Pages rule put on the phone).
    func loadingPage() -> MockBrowserTab {
        let page = MockBrowserEngine(completesNavigationsImmediately: false).makeMockTab(BrowserTabConfiguration())
        page.load(URL(string: url)!)
        page.evaluationResult = self.page().evaluationResult
        return page
    }

    func makeWatchedExporter(of page: MockBrowserTab, settle: Duration, looked: @escaping () -> Void,
                  readCookies: @escaping () async throws -> [BrowserCookie]) throws -> MobileSiteDataExporter {
        let model = NSObject()
        return try MobileSiteDataExporter(model: model, currentModel: { model },
            page: { _ in page }, identity: { $0 },
            snapshot: { _, page in
                looked()
                return .init(profileID: BrowserProfileRecord.wireID(for: page.profileID), incognito: false, agentsProfile: false,
                    url: page.state.url?.absoluteString, navigation: page.state.activeNavigation?.rawValue,
                    documents: page.state.commits, isLoading: page.state.isLoading)
            },
            readCookies: { _ in try await readCookies() },
            evaluate: { try await $0.evaluate($1, world: $2, gesture: $3) },
            settle: settle)
    }

    /// RED before: the read refused a page still loading at once (pageChanged), so the phone opened it signed out
    /// (T3, a fleet pair on 2026-12-06: "site-data closed: unavailable", the page signed out under Always Allow).
    @Test func aPageStillLoadingIsReadOnceItsLoadEnds() async throws {
        let page = loadingPage()
        let target = try #require(URL(string: url))
        let navigation = try #require(page.state.activeNavigation)
        #expect(page.state.isLoading)
        let cookie = BrowserCookie(name: "session", value: "private", domain: "example.com", path: "/",
            expires: nil, secure: false, httpOnly: true)
        var finishing: Task<Void, Never>?
        var cookieReads = 0
        // The engine ends the load a moment after the read first looked at the page (a later main-actor turn).
        let exporter = try makeWatchedExporter(of: page, settle: .seconds(30), looked: {
            guard finishing == nil else { return }
            finishing = Task {
                page.simulate(.committed(navigation, url: target))
                page.simulate(.finished(navigation))
            }
        }, readCookies: {
            #expect(!page.state.isLoading)
            cookieReads += 1
            return [cookie]
        })
        let result = try await exporter.read(request)
        #expect(finishing != nil)
        #expect(result.cookies.map(\.name) == ["session"])
        #expect(result.localStorage.first?.items == [["theme", "dark"]])
        #expect(cookieReads == 1)
    }

    /// A page that still loads when the wait ends is refused, as before, and its store is never read.
    @Test func aPageThatNeverFinishesLoadingIsRefusedAfterTheWait() async throws {
        let page = loadingPage()
        var cookieReads = 0
        let exporter = try makeWatchedExporter(of: page, settle: .milliseconds(50), looked: {},
            readCookies: { cookieReads += 1; return [] })
        let start = ContinuousClock.now
        await #expect(throws: MobileSiteDataExportError.pageChanged) { try await exporter.read(request) }
        #expect(ContinuousClock.now - start >= .milliseconds(50))
        #expect(cookieReads == 0)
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
}
