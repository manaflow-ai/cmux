import AppKit; public import CmuxNextBrowserCore

extension WebKitTab: BrowserHibernationSource, BrowserHistoryStartTab, BrowserAutomationWebKitTab {
    public var supportsHibernation: Bool { true }
    public var showsFormSubmission: Bool { restored.showsFormSubmission }
    public var hasNativeURL: Bool { webView.url != nil }
    public var currentHistoryURLString: String? { webView.backForwardList.currentItem?.url.absoluteString }
    public func scrollOnLoad(to y: Double) { restored.scrollOnLoad(to: y) }
    public var allowsNotifications: Bool {
        guard let url = state.url, let origin = PageInfoSite.origin(of: url) else { return false }
        return sitePermissions.setting(.notifications, for: origin) == .allow
    }
    public func hibernationState() -> BrowserRestoreState? { (webView.interactionState as? Data).map(BrowserRestoreState.webKit) }
    @discardableResult
    public func restore(_ state: BrowserRestoreState) -> Bool {
        guard case .webKit(let data) = state, !data.isEmpty else { return false }
        formResubmission.restoring = true; formResubmission.restoreData = data; webView.interactionState = data
        return true
    }
}

extension CEFTab: BrowserHibernationSource {
    static let navigationRestoreForkAPI: Int32 = 10
    public var supportsHibernation: Bool {
        guard let shim = runtime.shim else { return false }
        return shim.navigationRestoreSupported() == 1 && shim.forkAPIVersion() >= Self.navigationRestoreForkAPI
    }
    public var showsFormSubmission: Bool { restored.showsFormSubmission }
    public var allowsNotifications: Bool { false }; public var needsAgentRenderWindow: Bool { agentRelay.needsRenderWindow }
    public var hasMachineStore: Bool { machineStore != nil }
    public func scrollOnLoad(to y: Double) { restored.scrollOnLoad(to: y) }
    public func hibernationState() -> BrowserRestoreState? {
        guard supportsHibernation, let browserID, let shim = runtime.shim,
              let raw = shim.tabNavigationState(browserID) else { return nil }
        defer { shim.free(raw) }
        return .chromium(String(cString: raw))
    }
}

extension HibernatedBrowserTab: BrowserRestorableHistorySource {
    public func savedHistoryState() -> BrowserRestoreState? { restoreState }
}
