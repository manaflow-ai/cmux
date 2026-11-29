import AppKit
import CmuxNextCompat
import Testing
import WebKit

/// Every private WebKit KVC key CmuxNext sets or reads resolves through KVC's own accessor search on
/// this WebKit (CheckedKVC). A key that stops resolving is skipped at run time instead of crashing
/// (manaflow-ai/cmux#65913); this suite says so in tests instead of the feature going quiet.
@MainActor @Suite struct WebKitPrivateKeysTests {
    @Test func webViewKeysResolve() {
        let webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        for key in ["drawsBackground", "addsVisitedLinks", "overrideDeviceScaleFactor"] {
            #expect(CheckedKVC.hasSetter(webView, forKey: key), "WKWebView has no KVC setter for \(key)")
        }
        for key in ["addsVisitedLinks", "_webProcessIdentifier", "_webProcessIsResponsive"] {
            #expect(CheckedKVC.hasGetter(webView, forKey: key), "WKWebView has no KVC getter for \(key)")
        }
        // The key that crashed Nightly: KVC's setter search for it finds nothing.
        #expect(!CheckedKVC.hasSetter(webView, forKey: "_addsVisitedLinks"))
    }

    @Test func preferenceKeysResolve() {
        let preferences = WKPreferences()
        for key in ["developerExtrasEnabled", "allowsPictureInPictureMediaPlayback"] {
            #expect(CheckedKVC.hasSetter(preferences, forKey: key), "WKPreferences has no KVC setter for \(key)")
        }
    }

    /// A bare web view's default depends on its process (off outside an app); the switch sets both ways.
    @Test func theVisitedLinksSwitchSetsBothWays() {
        let webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        #expect(CheckedKVC.set("addsVisitedLinks", to: true, on: webView))
        #expect((CheckedKVC.get("addsVisitedLinks", of: webView) as? NSNumber)?.boolValue == true)
        #expect(CheckedKVC.set("addsVisitedLinks", to: false, on: webView))
        #expect((CheckedKVC.get("addsVisitedLinks", of: webView) as? NSNumber)?.boolValue == false)
    }
}
