import AppKit
@testable import CmuxNextDesign
import CmuxNextDesignTokens
import CmuxNextTestSupport
import CmuxTheme
import Foundation
import Testing
import WebKit

/// `appearance.fontSmoothing` reaches every cmux web page through the one web theme
/// (``WebTheme``): `antialiased` and `subpixel` win over each page's own `-webkit-font-smoothing`
/// (the chat's stylesheets set `antialiased` on many rules), live, with no reload; `auto` gives the
/// pages the smoothing native text draws with, so web text on a page and native text beside it draw
/// the same pixels (Liquid Glass Parity: WebKit text exact only with the same smoothing on both sides,
/// matrix run 10). The page script still takes `auto` (no rule) for a page outside the app's theme.
@MainActor @Suite(.serialized) struct WebFontSmoothingTests {
    @MainActor final class Loader: NSObject, WKNavigationDelegate {
        var done: CheckedContinuation<Void, Never>?
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            done?.resume()
            done = nil
        }
    }

    private static let html = """
    <html><body><p id="styled" style="-webkit-font-smoothing:antialiased">styled</p><p id="plain">plain</p></body></html>
    """

    private func page(bootstrap: Bool = true) async throws -> (WKWebView, Loader) {
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        let loader = Loader()
        web.navigationDelegate = loader
        await withCheckedContinuation { continuation in
            loader.done = continuation
            web.loadHTMLString(Self.html, baseURL: nil)
        }
        if bootstrap { _ = try await web.evaluateJavaScript(WebTheme.bootstrapScript) }
        return (web, loader)
    }

    private func smoothing(_ web: WKWebView, _ id: String) async throws -> String {
        let value = try await web.evaluateJavaScript("getComputedStyle(document.getElementById('\(id)')).webkitFontSmoothing")
        return value as? String ?? ""
    }

    private func apply(_ web: WKWebView, _ mode: String) async throws {
        _ = try await web.evaluateJavaScript("window.cmuxTheme.apply({variables:{},colorScheme:'light',fontSmoothing:'\(mode)'})")
    }

    @Test func oneSettingDrivesEveryElementLive() async throws {
        let (web, loader) = try await page()
        try await apply(web, "subpixel")
        #expect(try await smoothing(web, "styled") == "subpixel-antialiased", "subpixel wins over the page's antialiased")
        #expect(try await smoothing(web, "plain") == "subpixel-antialiased")
        try await apply(web, "antialiased")
        #expect(try await smoothing(web, "styled") == "antialiased")
        #expect(try await smoothing(web, "plain") == "antialiased", "antialiased reaches text the page left on auto")
        try await apply(web, "auto")
        #expect(try await smoothing(web, "styled") == "antialiased", "auto gives the page its own style back")
        #expect(try await smoothing(web, "plain") == "auto")
        withExtendedLifetime(loader) {}
    }

    @Test func theThemePayloadCarriesTheSmoothingNativeTextDraws() throws {
        let theme = WebTheme(ThemeTokens.derive(from: ThemeInput(background: ThemeRGB(hex: 0x101018), foreground: ThemeRGB(hex: 0xE8E8F0))))
        let payload = try #require(JSONSerialization.jsonObject(with: Data(theme.payloadJSON.utf8)) as? [String: Any])
        let native = ProcessFontSmoothing.chrome.smoothsStems ? "subpixel" : "antialiased"
        #expect(payload["fontSmoothing"] as? String == native, "the default draws pages as native text draws")
    }

    /// `auto` resolves to the native smoothing; an explicit choice is sent as it is.
    @Test func autoFollowsNativeTextAndAChoiceStays() {
        let on = ProcessFontSmoothing(smoothsStems: true), off = ProcessFontSmoothing(smoothsStems: false)
        #expect(WebTheme.pageSmoothing(.auto, native: on) == "subpixel")
        #expect(WebTheme.pageSmoothing(.auto, native: off) == "antialiased")
        #expect(WebTheme.pageSmoothing(.antialiased, native: on) == "antialiased")
        #expect(WebTheme.pageSmoothing(.subpixel, native: off) == "subpixel")
    }

    /// If document-start missed `WebTheme.bootstrapScript` (leaving `window.cmuxTheme` undefined),
    /// `ensureAndApplyScript(seeThrough: true)` self-heals `window.cmuxSeeThroughPage`, `#cmux-theme`
    /// (with the see-through `linear-gradient(...)` rule), and `data-cmux-font-smoothing`, and stays
    /// idempotent on already-bootstrapped pages.
    @Test func ensureAndApplySelfHealsMissedBootstrapAndSeeThroughOnChromium() async throws {
        let (web, loader) = try await page(bootstrap: false)
        let theme = WebTheme(ThemeTokens.derive(from: ThemeInput(background: ThemeRGB(hex: 0x101018), foreground: ThemeRGB(hex: 0xE8E8F0))))
        let expected = theme.fontSmoothing == "subpixel" ? "subpixel-antialiased" : "antialiased"
        #expect(try await web.evaluateJavaScript("!!document.getElementById('cmux-theme')") as? Bool == false)
        _ = try await web.evaluateJavaScript(theme.ensureAndApplyScript(seeThrough: true))
        let seeThrough = try await web.evaluateJavaScript("window.cmuxSeeThroughPage === true") as? Bool == true
        let bootstrapped = try await web.evaluateJavaScript("window.cmuxTheme && window.cmuxTheme.bootstrapped === true") as? Bool == true
        let themeStyleCount = try await web.evaluateJavaScript("document.querySelectorAll('#cmux-theme').length") as? Int ?? -1
        #expect(seeThrough)
        #expect(bootstrapped)
        #expect(themeStyleCount == 1)
        let styleText = try await web.evaluateJavaScript("document.getElementById('cmux-theme').textContent") as? String ?? ""
        #expect(styleText.contains("linear-gradient("))
        let datasetSmoothing = try await web.evaluateJavaScript("document.documentElement.dataset.cmuxFontSmoothing") as? String ?? ""
        let computedSmoothing = try await smoothing(web, "styled")
        #expect(datasetSmoothing == theme.fontSmoothing)
        #expect(computedSmoothing == expected)

        // Running again on an already-bootstrapped page does not duplicate #cmux-theme.
        _ = try await web.evaluateJavaScript(theme.ensureAndApplyScript(seeThrough: true))
        let idempotentThemeStyleCount = try await web.evaluateJavaScript("document.querySelectorAll('#cmux-theme').length") as? Int ?? -1
        #expect(idempotentThemeStyleCount == 1)

        if MathProofEmitter.isEnabled {
            let src = "WebFontSmoothingTests.ensureAndApplySelfHealsMissedBootstrapAndSeeThroughOnChromium"
            MathProofEmitter.record("web_theme_bootstrapped", op: .eq, actual: bootstrapped, expected: true, source: src)
            MathProofEmitter.record("web_theme_see_through", op: .eq, actual: seeThrough, expected: true, source: src)
            MathProofEmitter.record("web_theme_style_tag_count", op: .eq, actual: themeStyleCount, expected: 1, unit: "nodes", source: src)
            MathProofEmitter.record("web_theme_font_smoothing", op: .eq, actual: computedSmoothing, expected: expected, source: src)
            MathProofEmitter.record("web_theme_idempotent_style_tag_count", op: .eq, actual: idempotentThemeStyleCount, expected: 1, unit: "nodes", source: src)
        }

        // On a WebKit page already bootstrapped without seeThrough, ensureAndApplyScript(seeThrough: false) leaves it unset.
        let (wkWeb, wkLoader) = try await page(bootstrap: true)
        _ = try await wkWeb.evaluateJavaScript(theme.ensureAndApplyScript(seeThrough: false))
        #expect(try await wkWeb.evaluateJavaScript("window.cmuxSeeThroughPage === undefined") as? Bool == true)
        #expect(try await wkWeb.evaluateJavaScript("document.querySelectorAll('#cmux-theme').length") as? Int == 1)
        withExtendedLifetime((loader, wkLoader)) {}
    }

    /// If a page's backdrop fallback (`installBackdropFallback` in glassState.ts) defined a no-op
    /// `window.cmuxTheme` stub before `WebTheme.bootstrapScript` ran, `ensureAndApplyScript(seeThrough: true)`
    /// replaces the stub, creates `#cmux-theme`, applies `data-cmux-font-smoothing`, and preserves
    /// `window.cmuxBackdropState`.
    @Test func ensureAndApplyReplacesPageBackdropFallbackStub() async throws {
        let (web, loader) = try await page(bootstrap: false)
        let theme = WebTheme(ThemeTokens.derive(from: ThemeInput(background: ThemeRGB(hex: 0x101018), foreground: ThemeRGB(hex: 0xE8E8F0))))
        _ = try await web.evaluateJavaScript(
            "window.cmuxBackdropState = { key: 'saved', image: null, rect: null, blur: 0, tint: 'transparent' };"
            + "window.cmuxTheme = { current: null, apply: function () {}, backdrop: function () {} };"
        )
        _ = try await web.evaluateJavaScript(theme.applyScript)
        #expect(try await web.evaluateJavaScript("!!document.getElementById('cmux-theme')") as? Bool == false, "plain applyScript hits the no-op stub")
        #expect(try await web.evaluateJavaScript("document.documentElement.dataset.cmuxFontSmoothing === undefined") as? Bool == true)

        _ = try await web.evaluateJavaScript(theme.ensureAndApplyScript(seeThrough: true))
        #expect(try await web.evaluateJavaScript("window.cmuxTheme && window.cmuxTheme.bootstrapped === true") as? Bool == true)
        #expect(try await web.evaluateJavaScript("window.cmuxSeeThroughPage === true") as? Bool == true)
        #expect(try await web.evaluateJavaScript("document.querySelectorAll('#cmux-theme').length") as? Int == 1)
        #expect(try await web.evaluateJavaScript("document.documentElement.dataset.cmuxFontSmoothing") as? String == theme.fontSmoothing)
        #expect(try await web.evaluateJavaScript("window.cmuxBackdropState && window.cmuxBackdropState.key") as? String == "saved")
        withExtendedLifetime(loader) {}
    }
}
