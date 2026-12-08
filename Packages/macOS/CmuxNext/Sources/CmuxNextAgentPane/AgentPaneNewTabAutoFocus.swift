import Foundation

/// Scripts coordinating New Tab HTML composer auto-focus suppression with `webviews/.../newtab/autoFocusSuppression.ts`.
/// Used when native chrome over a New Tab page (e.g. `NewTabOmnibarRow` on Cmd-L or click) takes the keyboard
/// before `nt-boot.js` or lazily-loaded React (`NewTabScreen` / `NewTabPage`) finishes mounting.
public struct AgentPaneNewTabAutoFocus {
    public init() {}
    /// Suppresses pending/future auto-focus in both early `nt-boot.js` and hydrated React.
    public static let suppressScript =
        "(() => { window.__cmuxNewTabSuppressAutoFocus = true; "
        + "if (window.__cmuxNewTabBoot && typeof window.__cmuxNewTabBoot.suppressFocus === 'function') { "
        + "window.__cmuxNewTabBoot.suppressFocus(); } "
        + "window.dispatchEvent(new Event('acpmux-newtab-suppress-focus')); })();"

    /// Re-enables auto-focus for a fresh New Tab adoption or explicit return to the page.
    public static let allowScript = "window.__cmuxNewTabSuppressAutoFocus = false;"

    /// Prefix for document-start injection when Cmd-L already ran before the document committed.
    public static func initialFlagScript(suppressed: Bool) -> String {
        suppressed ? "window.__cmuxNewTabSuppressAutoFocus=true;" : ""
    }
}
