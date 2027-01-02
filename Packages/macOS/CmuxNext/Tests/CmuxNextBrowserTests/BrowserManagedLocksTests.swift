import AppKit
@testable import CmuxNextBrowser
@testable import CmuxNextBrowserCore
import CmuxNextTestSupport
import Foundation
import Testing

/// Classic cmux's browser locks (cmux#89361), with the cases of classic's `BrowserURLAllowlistPolicyTests`.
@Suite struct BrowserOriginPolicyTests {
    private static func blocks(_ policy: BrowserOriginPolicy, _ url: String) -> Bool { policy.blocks(URL(string: url)!) }

    @Test(arguments: [
        ("example.com", "https://example.com/path", true),
        ("Example.com", "https://example.com./path", true),
        ("example.com", "https://www.example.com/path", false),
        ("example.com", "https://example.com.evil.org", false),
        ("*.example.com", "https://www.example.com/path", true),
        ("*.example.com", "https://example.com/path", false),
        ("https://git.example.com", "http://git.example.com", false),
        ("https://git.example.com/", "https://git.example.com/path", true),
        ("example.com:8443", "https://example.com:8443/", true),
        ("example.com:8443", "https://example.com/", false),
        ("example.com", "ftp://example.com/file", false),
        ("example.com", "https://example.com@evil.org/", false),
        ("a.org, b.org;c.org\nd.org", "https://d.org", true),
    ])
    func anAllowlistOpensOnlyWhatItNames(rule: String, url: String, opens: Bool) {
        #expect(Self.blocks(BrowserOriginPolicy(allowlist: [rule]), url) == !opens)
    }

    @Test(arguments: ["", "ftp://example.com", "https://example.com/path", "example.com:99999", "example.com:port", "example.com:", "*example.com"])
    func aRuleItCannotReadOpensNothing(rule: String) {
        #expect(Self.blocks(BrowserOriginPolicy(allowlist: [rule]), "https://example.com/path"))
    }

    @Test func anEmptyListBlocksEveryWebsiteAndKeepsThisMacsOwnPages() {
        let policy = BrowserOriginPolicy(allowlist: [])
        for url in ["https://example.com", "http://app.localtest.me:3000", "data:text/html,x", "file://server.example/share/a.html"] {
            #expect(Self.blocks(policy, url), "\(url)")
        }
        for url in ["http://localhost:3000/app", "http://127.0.0.1:5173", "http://[::1]:8080/", "http://0.0.0.0:8000", "http://dev.localhost:3000",
                    "file:///tmp/index.html", "file://localhost/tmp/index.html", "about:blank", "cmux-page://cmux/newtab"] {
            #expect(!Self.blocks(policy, url), "\(url)")
        }
    }

    @Test func localhostAndFilesTurnOffWithAndWithoutAList() {
        for list in [nil, ["localhost", "example.com"]] as [[String]?] {
            let noLocalhost = BrowserOriginPolicy(allowlist: list, allowsLocalhost: false)
            #expect(Self.blocks(noLocalhost, "http://localhost:3000"))
            #expect(Self.blocks(noLocalhost, "http://127.0.0.1:5173"))
            #expect(!Self.blocks(noLocalhost, "https://example.com"))
            #expect(!Self.blocks(noLocalhost, "file:///tmp/a.html"))
            let noFiles = BrowserOriginPolicy(allowlist: list, allowsLocalFiles: false)
            #expect(Self.blocks(noFiles, "file:///tmp/a.html"))
            #expect(!Self.blocks(noFiles, "http://localhost:3000"))
        }
    }

    @Test func aBrowserTurnedOffOpensOnlyCmuxsOwnPages() {
        let policy = BrowserOriginPolicy(browserOff: true)
        for url in ["https://example.com", "http://localhost:3000", "file:///tmp/a.html"] { #expect(Self.blocks(policy, url), "\(url)") }
        #expect(!Self.blocks(policy, "about:blank"))
        #expect(!Self.blocks(.none, "https://example.com"))
    }
}

/// The locks in the engines themselves: what a tab does with a page the organization blocks.
@MainActor @Suite(.closesItsWindows, .serialized, .timeLimit(.minutes(1))) struct BrowserManagedLocksTests {
    private func page(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "cmux-locks-\(UUID().uuidString)-\(name).html")
        try Data("<title>\(name)</title>".utf8).write(to: url)
        return url
    }

    @Test func webKitRefusesABlockedPageAndSaysWhy() async throws {
        let engine = WebKitEngine(fileInput: NoFileInput(), stores: .inMemory())
        engine.stores.managedLocks.origins = BrowserOriginPolicy(allowsLocalFiles: false)
        let url = try page("blocked")
        defer { try? FileManager.default.removeItem(at: url) }
        let tab = engine.makeWebKitTab()
        defer { tab.close() }
        tab.load(url)
        try await Self.until("the page is refused") { tab.state.loadError != nil }
        #expect(tab.state.loadError?.code == ChromiumNetError.blockedByAdministrator)
    }

    /// A profile installed while the page is open: the page answers to it without a restart.
    @Test func aPageOpenWhenTheLockArrivesIsRefused() async throws {
        let engine = WebKitEngine(fileInput: NoFileInput(), stores: .inMemory())
        let url = try page("open")
        defer { try? FileManager.default.removeItem(at: url) }
        let tab = engine.makeWebKitTab()
        defer { tab.close() }
        tab.load(url)
        try await Self.until("the page loads") { tab.state.title == "open" }
        #expect(tab.state.loadError == nil)

        engine.stores.managedLocks.origins = BrowserOriginPolicy(allowsLocalFiles: false)
        engine.managedLocksChanged()
        try await Self.until("the open page is refused") { tab.state.loadError?.code == ChromiumNetError.blockedByAdministrator }
    }

    @Test func anEarlierProceedPastACertificateWarningStopsCounting() {
        let engine = WebKitEngine(fileInput: NoFileInput(), stores: .inMemory())
        engine.allowCertificateException(host: "self-signed.example", profile: .default)
        #expect(engine.hasCertificateException("self-signed.example", profile: .default))
        engine.stores.managedLocks.refusesCertificateBypass = true
        #expect(!engine.hasCertificateException("self-signed.example", profile: .default))
        engine.managedLocksChanged()
        // Lifting the lock later does not bring the old choice back.
        engine.stores.managedLocks.refusesCertificateBypass = false
        #expect(!engine.hasCertificateException("self-signed.example", profile: .default))
    }

    @Test func proceedIsUnavailableWhileTheOrganizationRefusesIt() {
        let engine = WebKitEngine(fileInput: NoFileInput(), stores: .inMemory())
        let tab = engine.makeWebKitTab()
        defer { tab.close() }
        #expect(!tab.refusesCertificateBypass)
        engine.stores.managedLocks.refusesCertificateBypass = true
        #expect(tab.refusesCertificateBypass)
    }

    fileprivate static func until(_ what: String, _ done: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !done() {
            guard ContinuousClock.now < deadline else {
                Issue.record("timed out: \(what)")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

/// Under the spare page suites' parent: it uses their stand-in shim (`SpareSpy`).
extension CEFSparePageSuites {
    @MainActor @Suite struct ManagedLocksTests {
        /// Chromium asks before each main-frame navigation (`cmux_shim_set_page_blocked_handler`).
        @Test func chromiumRefusesABlockedPageInItsTab() async throws {
            let (runtime, root) = try CEFSparePageSuites.CEFSparePageTests.runtime()
            defer { CEFSparePageSuites.CEFSparePageTests.tearDown(runtime, root) }
            let (_, tab, _) = try CEFSparePageSuites.CEFSparePageTests.liveHost(runtime)
            #expect(!runtime.blocksPage("https://example.com/", browser: 10))

            runtime.stores.managedLocks.origins = BrowserOriginPolicy(allowlist: ["*.example.com"])
            #expect(!runtime.blocksPage("https://docs.example.com/", browser: 10))
            #expect(!runtime.blocksPage("chrome://settings/", browser: 10))
            #expect(runtime.blocksPage("https://example.com/", browser: 10))
            try await BrowserManagedLocksTests.until("the tab says why") { tab.state.loadError?.code == ChromiumNetError.blockedByAdministrator }
        }
    }
}
