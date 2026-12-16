import Foundation

/// The script that carries the chrome and page scales, and a look's composer metrics, to every cmux page.
extension DesignSettings {
    /// Sets the chrome multiplier and the effective page zoom used by web column sizing. The latter
    /// is passed explicitly by page hosts so Agent Chat Zoom is included without making generic pages
    /// depend on the agent setting; a change event lets chat row measurement follow CSS immediately.
    public func interfaceScaleScript(pageZoom: Double? = nil) -> String {
        let effectivePageZoom = max(pageZoom ?? Double(uiScale), 0.01)
        return "document.documentElement.style.setProperty('--cmux-interface-scale', '\(Typography.pageScale)');"
            + "document.documentElement.style.setProperty('--cmux-density-scale', '\(Typography.pageDensityScale)');"
            + "document.documentElement.style.setProperty('--cmux-density-text-scale', '\(Typography.pageDensityTextScale)');"
            + "document.documentElement.style.setProperty('--cmux-chat-text-scale', '\(Typography.pageChatTextScale)');"
            + "if (window.__cmuxSyncPageZoom) { window.__cmuxSyncPageZoom(); } else { document.documentElement.style.setProperty('--cmux-ui-scale', '\(effectivePageZoom)'); }"
            + composerScript
            + "document.documentElement.style.setProperty('--cmux-row-text-scale', '\(Typography.pageRowTextScale)');"
            + "document.documentElement.style.setProperty('--cmux-row-icon-scale', '\(Typography.pageRowIconScale)');"
            + "window.dispatchEvent(new Event('cmux-ui-scale-change'))"
    }
    private var composerScript: String {
        let tokens = Metrics.tokens.tokens
        let values: [(String, String?)] = [
            ("--cmux-composer-zoom", tokens["composerZoom"].map { Self.cssNumber($0) }),
            ("--cmux-composer-column", tokens["composerMaxWidth"].map { "min(\(Self.cssNumber($0))px, 100%)" }),
            ("--cmux-composer-pad-block", nil),
            // A look's composer padding (`appearance.metrics.composerPadding`); unset keeps the density's.
            ("--cmux-composer-inset", overrides[.composerPadding].map { "\(Self.cssNumber(Double($0)))px" }),
            ("--cmux-composer-text-size", nil),
            ("--cmux-composer-icon-size", nil),
            ("--cmux-composer-chip-text-size", nil),
            ("--cmux-composer-row-radius-extra", nil),
            ("--cmux-chat-editor-min", tokens["chatEditorMin"].map { "\(Self.cssNumber($0))px" }),
            // A look's one-line composer height (`appearance.metrics.composerMinHeight`); unset keeps the density's.
            ("--cmux-composer-box", overrides[.composerMinHeight].map { "\(Self.cssNumber(Double($0)))px" }),
        ]
        return values.map { name, value in
            "document.documentElement.style.setProperty('\(name)', '\(value ?? "")');"
        }.joined()
    }
    private static func cssNumber(_ value: Double) -> String { String(format: "%g", value) }
}
