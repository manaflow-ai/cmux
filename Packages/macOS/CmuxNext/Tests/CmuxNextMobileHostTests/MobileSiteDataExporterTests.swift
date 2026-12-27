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
            "origin": .string("https://example.com"), "session": .array([]),
            "local": .array([.array([.string("theme"), .string("dark")])]),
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

    static let signIn = BrowserCookie(name: "session", value: "s1", domain: ".example.com", path: "/", expires: nil, secure: true, httpOnly: true)

    /// The mock's reload completes at once, as a fast reload can between two samples: URL, active navigation (nil)
    /// and isLoading read as before, and only the document count moves.
    @Test func aCompletedSameURLReloadMovesOnlyTheDocumentCount() {
        let page = page()
        let before = page.state
        page.reload()
        #expect(page.state.url == before.url)
        #expect(page.state.activeNavigation == nil && before.activeNavigation == nil)
        #expect(page.state.isLoading == before.isLoading)
        #expect(page.state.commits == before.commits + 1)
    }

    /// Cookies of one document never go with storage of the next. A page that keeps reloading used to refuse the whole
    /// export, and the phone's page opened signed out for good; its cookies go alone now.
    @Test func aPageThatKeepsReloadingSendsItsCookiesWithoutStorage() async throws {
        let page = page()
        var reads = 0
        let exporter = try makeExporter(page: page, incognito: false, agentsProfile: false,
            isCurrent: { true }, readCookies: { reads += 1; return [Self.signIn] }, afterEvaluation: { page.reload() })
        let result = try await exporter.read(request)
        #expect(result.cookies.map(\.value) == ["s1"])
        #expect(result.localStorage.isEmpty && result.sessionStorage.isEmpty)
        #expect(reads == MobileSiteDataExporter.attempts)
    }

    /// One reload during the read: the pair is read again from the new document.
    @Test func aReloadDuringTheReadReadsThePairAgain() async throws {
        let page = page()
        var reads = 0
        let exporter = try makeExporter(page: page, incognito: false, agentsProfile: false, isCurrent: { true }, readCookies: {
            reads += 1
            if reads == 1 { page.reload() }
            return [BrowserCookie(name: "session", value: "s\(reads)", domain: ".example.com", path: "/", expires: nil, secure: true, httpOnly: true)]
        })
        let result = try await exporter.read(request)
        #expect(result.cookies.map(\.value) == ["s2"], "the new document's cookies")
        #expect(result.localStorage.first?.items == [["theme", "dark"]])
    }

    /// The phone opens a tab as the Mac lists it: the Mac's page is still loading, on a sign-in redirect, or its router
    /// moved the address on. All three refused the export.
    @Test func aPageThatMovedOnFromTheAskedAddressStillHandsItsSignInOver() async throws {
        let page = page()
        page.load(URL(string: "https://example.com/app/team/inbox")!)
        let exporter = try makeExporter(page: page, incognito: false, agentsProfile: false, isCurrent: { true }, readCookies: { [Self.signIn] })
        let result = try await exporter.read(request)
        #expect(result.cookies.map(\.value) == ["s1"])
        #expect(result.localStorage.first?.origin == "https://example.com")
    }

    /// A page that throws (storage blocked) or never answers costs its storage, not its cookies.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func aPageThatDoesNotAnswerStillSendsItsCookies(throwing: Bool) async throws {
        let model = NSObject(), page = page()
        let exporter = try MobileSiteDataExporter(model: model, currentModel: { model }, page: { _ in page }, identity: { $0 },
            snapshot: { _, page in .init(profileID: "p", incognito: false, agentsProfile: false, commits: page.state.commits) },
            readCookies: { _ in [Self.signIn] },
            evaluate: { _, _, _, _ in
                if throwing { throw CancellationError() }
                try await Task.sleep(for: .seconds(3600))
                return .null
            })
        let result = try await exporter.read(request)
        #expect(result.cookies.map(\.value) == ["s1"])
        #expect(result.localStorage.isEmpty)
    }

    @Test func partitionAndSessionStorageGoToRust() async throws {
        let page = page()
        page.evaluationResult = .object(["origin": .string("https://example.com"), "local": .array([]),
                                         "session": .array([.array([.string("tenant"), .string("a")])])])
        let chips = BrowserCookie(name: "sid", value: "v", domain: "example.com", path: "/", expires: nil, secure: true, httpOnly: true,
                                  partitionSite: "https://other.test", partitionCrossSiteAncestor: true)
        let exporter = try makeExporter(page: page, incognito: false, agentsProfile: false, isCurrent: { true }, readCookies: { [chips] })
        let result = try await exporter.read(request)
        #expect(result.cookies.first?.partitionSite == "https://other.test")
        #expect(result.cookies.first?.partitionCrossSiteAncestor == true)
        #expect(result.sessionStorage.first?.items == [["tenant", "a"]])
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
                commits: page.state.commits) },
            readCookies: { _ in currentPage = self.page(); return [] },
            evaluate: { try await $0.evaluate($1, world: $2, gesture: $3) })
        await #expect(throws: MobileSiteDataExportError.pageChanged) { try await exporter.read(request) }
        #expect(currentPage !== original)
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

    /// The tab moved to another site: its cookies for the asked site are right, its page's storage is not that site's.
    @Test func anotherSitesPageNeverSendsItsStorage() async throws {
        let page = page()
        page.evaluationResult = .object(["origin": .string("https://other.test"), "session": .array([]),
            "local": .array([.array([.string("theirs"), .string("x")])])])
        let exporter = try makeExporter(page: page, incognito: false, agentsProfile: false,
            isCurrent: { true }, readCookies: { [Self.signIn] })
        let result = try await exporter.read(request)
        #expect(result.cookies.count == 1)
        #expect(result.localStorage.isEmpty && result.sessionStorage.isEmpty)
    }
}
