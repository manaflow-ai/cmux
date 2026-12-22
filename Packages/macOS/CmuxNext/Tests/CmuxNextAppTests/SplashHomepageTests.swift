import AppKit
import CmuxNextBrowser
@testable import CmuxNextOnboarding
import Testing
import WebKit

@MainActor @Suite(.serialized)
struct SplashHomepageTests {
    @Test func homepageUsesTheCompactLayoutAtTheSplashPaneAspectRatio() throws {
        #expect(ImmersiveDemoContent.splashWebappBrowserURL?.absoluteString == "https://cmux.com/")
        #expect(SplashHomepage.viewport(for: .zero) == nil)
        // Frames of the right column in the laptop and large display previews.
        for column in [CGSize(width: 413, height: 521), CGSize(width: 537, height: 644)] {
            let size = CGSize(width: column.width, height: floor(column.height * (1 - SplashHomepage.terminalShare)) - 72)
            let viewport = try #require(SplashHomepage.viewport(for: size))
            #expect(viewport.width == 630)
            // The footer links end at 341 px. The product screenshot starts at 381 px.
            #expect((342...380).contains(viewport.height))
            let scale = size.width / CGFloat(viewport.width)
            #expect(abs(size.height - CGFloat(viewport.height) * scale) < 1)
        }
    }

    @Test func splashUsesAnIsolatedPageAndShowsTheFallbackUntilItLoads() async throws {
        let engine = WebKitEngine(fileInput: NoFileInput(), stores: .inMemory())
        #expect(SplashHomepage.tabURL?.scheme == "data")
        let tab = engine.makeWebKitTab(initialURL: SplashHomepage.tabURL)
        defer { tab.close() }
        tab.contentView.frame = CGRect(x: 0, y: 0, width: 413, height: 230)
        let image = await SplashHomepage.loadFallback()
        var requests = 0
        for _ in 0..<2 {
            let installed = SplashHomepage.install(in: tab, image: image) { _, _ in requests += 1 }
            #expect(installed)
        }
        #expect(requests == 1)
        #expect(tab.deviceEmulation?.width == 630)
        let preview = try #require(tab.webView.subviews.compactMap { $0 as? SplashHomepage }.first)
        #expect(!preview.page.configuration.websiteDataStore.isPersistent)
        #expect(preview.page.isHidden)
        let fallback = try #require(preview.subviews.compactMap { $0 as? NSImageView }.first)
        #expect(fallback.image?.size == CGSize(width: 630, height: 450))
        #expect(fallback.imageAlignment == .alignTop)

        // A late load replaces the image without a second request or a change to browser zoom.
        preview.page.loadHTMLString("<!doctype html><body style='height:1200px'></body>", baseURL: ImmersiveDemoContent.splashWebappBrowserURL)
        let deadline = ContinuousClock.now + .seconds(5)
        while preview.page.isHidden && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(!preview.page.isHidden)
        let scrollY = try await preview.page.evaluateJavaScript("window.scrollY") as? Int
        #expect(scrollY == 64)
        #expect(tab.state.url?.scheme == "data")
        #expect(tab.state.zoom == 1)
    }

    @Test func managedBlocklistKeepsTheLocalImageWithoutLoadingTheSite() async throws {
        let engine = WebKitEngine(fileInput: NoFileInput(), stores: .inMemory())
        engine.urlFilter = BrowserURLFilter(blocklist: ["cmux.com"], allowlist: [])
        let tab = engine.makeWebKitTab(initialURL: SplashHomepage.tabURL)
        defer { tab.close() }
        tab.contentView.frame = CGRect(x: 0, y: 0, width: 413, height: 230)
        let image = await SplashHomepage.loadFallback()
        let installed = SplashHomepage.install(in: tab, image: image) { _, _ in Issue.record("Blocked site requested") }
        #expect(installed)
        let preview = try #require(tab.webView.subviews.compactMap { $0 as? SplashHomepage }.first)
        #expect(preview.page.isHidden)
        #expect(preview.subviews.compactMap { $0 as? NSImageView }.first?.image != nil)
    }
}
