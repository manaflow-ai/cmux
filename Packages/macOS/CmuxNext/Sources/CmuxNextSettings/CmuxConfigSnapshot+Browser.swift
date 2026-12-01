/// The browser's address bar keys (`browser.searchEngine`, `browser.omnibar.*`) and password keys
/// (`browser.passwords.*`, read live from the effective root by `BrowserPasswordsSetting.current`;
/// parsed here for their diagnostics).
nonisolated extension CmuxConfigSnapshot {
    static func parseBrowser(_ root: JSONValue, into snapshot: inout CmuxConfigSnapshot) {
        snapshot.browserOmnibar = BrowserOmnibarSetting.parse(root, diagnostics: &snapshot.diagnostics)
        _ = BrowserPasswordsSetting.parse(root, diagnostics: &snapshot.diagnostics)
        _ = BrowserVerificationAutofillSetting.parse(root, diagnostics: &snapshot.diagnostics)
        _ = BrowserToolbarButtonsSetting.parse(root, diagnostics: &snapshot.diagnostics) // the app reads the root (`current`)
        if let diagnostic = SiteInfoAgentRowsSetting().parse(root).1 { snapshot.diagnostics.append(diagnostic) }
    }
}

extension CmuxConfigSnapshot {
    /// `browser.siteInfo.agentRows` (``SiteInfoAgentRowsSetting``): off when unset or invalid.
    public var browserSiteInfoAgentRows: Bool { SiteInfoAgentRowsSetting().value(in: root) }
}
