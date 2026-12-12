import CmuxNextDesign
import CmuxNextSettings

/// Per-page language override. When nil on a ``PageWebView``, the page follows
/// `DesignSettings.shared.appLanguage`. Onboarding sets this on its own overlay and HUD pages so
/// switching onboarding's language never mutates the live app window or `app.language`.
public enum PageLanguageOverride: Equatable, Sendable {
    case system
    case code(String)
}

// `app.language` reaches every first-party page: the page owns the language override and its
// fallbacks (webviews' `__cmuxSetAppLanguage`); this side only hands it the chosen code
// (`DesignSettings.appLanguage`, nil for System). Pushed on every new document
// (``documentFinished()``, a claimed pooled page) and, by ``AppLanguageApplier``, to every live
// page when the setting changes: O(pages) per change, nothing per frame.
extension PageWebView {
    /// The call that hands a page its language: the code as a JSON string, or `null` for System.
    /// Optional-called: a page bundle older than the global ignores it.
    public nonisolated static func languageScript(_ code: String?, refresh: Bool = false) -> String {
        "window.__cmuxSetAppLanguage?.(\(code.map { JSONValue.string($0).compactText } ?? "null"), \(refresh ? "true" : "false"));"
    }

    /// Pushes the page's language (its ``languageOverride`` if set, otherwise the app's language)
    /// to the loaded document (a page still loading gets it at its finish).
    public func applyLanguage(refresh: Bool = false) {
        guard loaded else { return }
        let code: String? = switch languageOverride {
        case .none: DesignSettings.shared.appLanguage
        case .system: nil
        case .code(let value): value
        }
        evaluateInPage(Self.languageScript(code, refresh: refresh))
    }
}
