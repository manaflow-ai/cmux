@testable import CmuxNextBrowser
import Foundation
import Testing

@MainActor
@Suite struct BrowserHTTPSFirstAndDownloadDangerTests {
    private actor UnsafeBackend: SafeBrowsingBackend {
        let hash: Data
        init(hash: Data) { self.hash = hash }
        func search(prefixes: [Data]) async throws -> SafeBrowsingSearchResult {
            SafeBrowsingSearchResult(
                matches: [SafeBrowsingMatch(fullHash: hash, threats: [.malware])],
                cacheDuration: .seconds(300)
            )
        }
    }

    @Test func httpsFirstModeUpgradesPublicAndRespectsExemptions() throws {
        let publicHTTP = try #require(URL(string: "http://example.com:80/docs?a=1"))
        let customPort = try #require(URL(string: "http://example.com:8080/api"))
        let localHTTP = try #require(URL(string: "http://localhost:3000/app"))
        let lanHTTP = try #require(URL(string: "http://192.168.1.10/status"))
        let bonjourHTTP = try #require(URL(string: "http://printer.local/"))
        let alreadyHTTPS = try #require(URL(string: "https://example.com/"))

        // Off: never upgrades.
        #expect(BrowserHTTPSFirstMode.off.upgradedURL(for: publicHTTP) == nil)
        #expect(BrowserHTTPSFirstMode.off.shimMode == 0)

        // Balanced: upgrades public HTTP, skips local/LAN/bonjour and proceeded hosts.
        #expect(BrowserHTTPSFirstMode.balanced.shimMode == 1)
        #expect(BrowserHTTPSFirstMode.balanced.upgradedURL(for: publicHTTP)?.absoluteString == "https://example.com/docs?a=1")
        #expect(BrowserHTTPSFirstMode.balanced.upgradedURL(for: customPort)?.absoluteString == "https://example.com:8080/api")
        #expect(BrowserHTTPSFirstMode.balanced.upgradedURL(for: localHTTP) == nil)
        #expect(BrowserHTTPSFirstMode.balanced.upgradedURL(for: lanHTTP) == nil)
        #expect(BrowserHTTPSFirstMode.balanced.upgradedURL(for: bonjourHTTP) == nil)
        #expect(BrowserHTTPSFirstMode.balanced.upgradedURL(for: alreadyHTTPS) == nil)
        #expect(BrowserHTTPSFirstMode.balanced.upgradedURL(for: publicHTTP, proceededHosts: ["example.com"]) == nil)

        // Strict: upgrades local HTTP too, still respects proceeded hosts.
        #expect(BrowserHTTPSFirstMode.strict.shimMode == 2)
        #expect(BrowserHTTPSFirstMode.strict.upgradedURL(for: localHTTP)?.absoluteString == "https://localhost:3000/app")
        #expect(BrowserHTTPSFirstMode.strict.upgradedURL(for: localHTTP, proceededHosts: ["localhost"]) == nil)

        // Fallback URL preserves path/query and clears :443.
        let https443 = try #require(URL(string: "https://example.com:443/path?x=2"))
        #expect(BrowserHTTPSFirstMode.insecureFallbackURL(for: https443)?.absoluteString == "http://example.com/path?x=2")
    }

    @Test func classifiesInsecureAndMixedContentDownloads() throws {
        let httpFile = try #require(URL(string: "http://files.example.com/app.dmg"))
        let httpsFile = try #require(URL(string: "https://files.example.com/app.dmg"))
        let localFile = try #require(URL(string: "http://127.0.0.1:8000/app.dmg"))
        let httpsPage = try #require(URL(string: "https://example.com/download"))
        let httpPage = try #require(URL(string: "http://example.com/download"))

        #expect(BrowserHTTPSFirstMode.balanced.insecureDownloadDanger(for: httpFile, fromPage: httpsPage) == .mixedContent)
        #expect(BrowserHTTPSFirstMode.off.insecureDownloadDanger(for: httpFile, fromPage: httpsPage) == .mixedContent)
        #expect(BrowserHTTPSFirstMode.balanced.insecureDownloadDanger(for: httpFile, fromPage: httpPage) == .insecureConnection)
        #expect(BrowserHTTPSFirstMode.off.insecureDownloadDanger(for: httpFile, fromPage: httpPage) == nil)
        #expect(BrowserHTTPSFirstMode.strict.insecureDownloadDanger(for: localFile, fromPage: httpsPage) == nil)
        #expect(BrowserHTTPSFirstMode.strict.insecureDownloadDanger(for: httpsFile, fromPage: httpsPage) == nil)
    }

    @Test func mapsChromiumDownloadDangerAndInsecureEnums() {
        #expect(BrowserDownloadDanger.fromChromium(dangerType: 0, insecureStatus: 0) == nil)
        #expect(BrowserDownloadDanger.fromChromium(dangerType: 6, insecureStatus: 2) == nil) // USER_VALIDATED + VALIDATED
        #expect(BrowserDownloadDanger.fromChromium(dangerType: 1, insecureStatus: 0) == .dangerousFile)
        #expect(BrowserDownloadDanger.fromChromium(dangerType: 2, insecureStatus: 0) == .maliciousURL)
        #expect(BrowserDownloadDanger.fromChromium(dangerType: 7, insecureStatus: 0) == .maliciousURL)
        #expect(BrowserDownloadDanger.fromChromium(dangerType: 3, insecureStatus: 0) == .maliciousContent)
        #expect(BrowserDownloadDanger.fromChromium(dangerType: 5, insecureStatus: 0) == .uncommonContent)
        #expect(BrowserDownloadDanger.fromChromium(dangerType: 8, insecureStatus: 0) == .unwantedSoftware)
        #expect(BrowserDownloadDanger.fromChromium(dangerType: 0, insecureStatus: 3) == .insecureConnection)
        #expect(BrowserDownloadDanger.fromChromium(dangerType: 0, insecureStatus: 4) == .insecureConnection)
        #expect(BrowserDownloadDanger.dangerousFile.isDangerous)
        #expect(BrowserDownloadDanger.insecureConnection.isInsecure)
    }

    @Test func warnedDownloadStaysStagedUntilKeepOrDiscard() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-danger-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Discard deletes the staged file and never publishes to finalURL.
        let p1 = try await BrowserDownloadPolicy.place(
            chosen: nil, suggestedFilename: "bad.dmg", directory: dir, reservations: BrowserDownloadReservations()
        ).get()
        try Data("payload".utf8).write(to: p1.temporaryURL)
        let d1 = BrowserDownload(sourceURL: URL(string: "https://evil.example/bad.dmg"), filename: p1.finalURL.lastPathComponent, quarantine: { _, _ in })
        d1.destination = p1.finalURL
        d1.placement = p1
        var discarded = false
        d1.discardWarningHandler = { discarded = true }
        d1.flagSecurityWarning(.maliciousURL)
        d1.complete(.finished)

        #expect(d1.status == .inProgress)
        #expect(d1.canKeepOrDiscardWarning)
        #expect(!d1.canPause)
        #expect(!FileManager.default.fileExists(atPath: p1.finalURL.path))
        #expect(FileManager.default.fileExists(atPath: p1.temporaryURL.path))

        d1.discardWarning()
        #expect(discarded)
        #expect(d1.status == .cancelled)
        #expect(!FileManager.default.fileExists(atPath: p1.finalURL.path))
        #expect(!FileManager.default.fileExists(atPath: p1.temporaryURL.path))

        // Keep Anyway runs keepWarningHandler, quarantines, and lands finalURL.
        let p2 = try await BrowserDownloadPolicy.place(
            chosen: nil, suggestedFilename: "warned.zip", directory: dir, reservations: BrowserDownloadReservations()
        ).get()
        try Data("ok".utf8).write(to: p2.temporaryURL)
        var quarantined = false
        let d2 = BrowserDownload(sourceURL: URL(string: "http://files.example.com/warned.zip"), filename: p2.finalURL.lastPathComponent, quarantine: { _, _ in
            quarantined = true
        })
        d2.destination = p2.finalURL
        d2.placement = p2
        var kept = false
        d2.keepWarningHandler = { kept = true; return true }
        d2.flagSecurityWarning(.insecureConnection)
        var finishedNotified = false
        d2.onFinish { _ in finishedNotified = true }
        d2.complete(.finished)

        #expect(d2.status == .inProgress)
        #expect(finishedNotified)
        #expect(!FileManager.default.fileExists(atPath: p2.finalURL.path))

        d2.keepAnyway()
        #expect(kept)
        #expect(quarantined)
        #expect(d2.status == .finished)
        #expect(d2.securityWarning == nil)
        #expect(FileManager.default.fileExists(atPath: p2.finalURL.path))

        // PageInfoSite classifies Safe Browsing and HTTPS-First errors (never secure padlock).
        var sbState = BrowserTabState()
        sbState.phase = .failed(BrowserLoadError.safeBrowsing(threat: .malware, failingURL: URL(string: "https://evil.example/")))
        #expect(PageInfoSite.omnibarSecurity(for: sbState) == .dangerous)
        #expect(PageInfoSite(state: sbState).connection == .dangerous)

        var httpState = BrowserTabState()
        httpState.phase = .failed(BrowserLoadError.httpsFirstWarning(for: URL(string: "http://legacy.example/")!))
        #expect(PageInfoSite.omnibarSecurity(for: httpState) == .insecure)
        #expect(PageInfoSite(state: httpState).connection == .insecure)
    }

    @Test func cefDownloadsHandlesAPI44SecurityAndSafeBrowsingBeforeAnswer() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-cef-dl-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let evilURL = try #require(URL(string: "https://evil.example/dropper.pkg"))
        let hash = try #require(SafeBrowsingURL(evilURL.absoluteString)?.fullHashes.first)
        let service = SafeBrowsingService(backend: UnsafeBackend(hash: hash))

        var answeredPath: String?
        var validatedDangerous: [Int32] = []
        var validatedInsecure: [Int32] = []
        let shim = CEFDownloadShim(
            start: { _, _ in true },
            answer: { _, path in answeredPath = path },
            control: { _, _ in },
            validateDangerous: { validatedDangerous.append($0); return true },
            validateInsecure: { validatedInsecure.append($0); return true }
        )
        let downloads = CEFDownloads(shim: { shim })
        downloads.directory = { dir }
        downloads.reservations = BrowserDownloadReservations()
        downloads.safeBrowsing = { service }

        var delivered: [BrowserDownload] = []
        downloads.deliver = { _, item in delivered.append(item) }

        downloads.handle(.started(id: 42, browser: 1, url: evilURL.absoluteString, suggestedName: "dropper.pkg", totalBytes: 100))
        for _ in 0..<40 where answeredPath == nil {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(5))
        }
        let item = try #require(delivered.first)
        #expect(answeredPath != nil)
        #expect(item.securityWarning == .maliciousURL)

        // A Chromium .security(0, 0) event must not wipe a Swift Safe Browsing warning.
        downloads.handle(.security(id: 42, dangerType: 0, insecureStatus: 0, path: "", url: evilURL.absoluteString))
        #expect(item.securityWarning == .maliciousURL)

        // Combined Chromium dangerous + insecure validates BOTH when the user chooses Keep Anyway.
        downloads.handle(.security(id: 42, dangerType: 1, insecureStatus: 3, path: "", url: evilURL.absoluteString))
        #expect(item.securityWarning == .dangerousFile)
        item.keepAnyway()
        #expect(validatedDangerous == [42])
        #expect(validatedInsecure == [42])
    }

    @Test func classifiesDangerousDownloadExtensionsAndDisablesChromiumViewsABHDialog() async throws {
        // Dangerous executable / disk-image / installer extensions require Keep/Discard confirmation.
        for name in ["installer.dmg", "UPDATE.DMG", "setup.pkg", "run.command", "script.sh", "payload.exe", "profile.mobileconfig", "tool.dmg."] {
            #expect(BrowserDownloadDanger.dangerousExtensionDanger(for: name) == .dangerousFile, "\(name)")
        }
        // Benign document/image/archive extensions remain unwarned.
        for name in ["report.pdf", "photo.png", "notes.txt", "archive.zip", "README", ""] {
            #expect(BrowserDownloadDanger.dangerousExtensionDanger(for: name) == nil, "\(name)")
        }
        // Chromium 159's Views ABH dialog rewrites fallback HTTP to a blank page in in-tree CEF;
        // disabling HttpsFirstDialogUi restores Chromium's full-page HTTPS-First interstitial.
        #expect(CEFSwitches.chromePromptOffSwitches.contains("disable-features=HttpsFirstDialogUi"))

        // CEFDownloads holds a .dmg download outside ~/Downloads even on loopback until Keep Anyway.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-cef-dmg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        var answeredPath: String?
        let shim = CEFDownloadShim(
            start: { _, _ in true },
            answer: { _, path in answeredPath = path },
            control: { _, _ in }
        )
        let downloads = CEFDownloads(shim: { shim })
        downloads.directory = { dir }
        downloads.reservations = BrowserDownloadReservations()
        var delivered: [BrowserDownload] = []
        downloads.deliver = { _, item in delivered.append(item) }

        downloads.handle(.started(id: 99, browser: 1, url: "http://127.0.0.1:8080/test.dmg", suggestedName: "test.dmg", totalBytes: 16))
        for _ in 0..<40 where answeredPath == nil {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(5))
        }
        let item = try #require(delivered.first)
        #expect(item.securityWarning == .dangerousFile)
        #expect(item.canKeepOrDiscardWarning)
        let staged = try #require(item.placement?.temporaryURL)
        try Data("fake-dmg".utf8).write(to: staged)
        downloads.handle(.done(id: 99, end: .complete, reason: 0, path: staged.path))
        #expect(item.status == .inProgress)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("test.dmg").path))
        item.discardWarning()
        #expect(item.status == .cancelled)
        #expect(!FileManager.default.fileExists(atPath: staged.path))
    }
}
