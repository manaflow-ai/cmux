public import CmuxNextCompat
nonisolated extension WebDevToolsCommand {
    /// Whether `engine` can run the command on its page.
    ///
    /// - Parameters:
    ///   - engine: The page's engine. A `WKWebView` that is not a browser
    ///     tab (Markdown, an agent chat) is `.webkit`.
    ///   - isBrowserTab: The target is a browser tab, not another web view
    ///     (full-page capture and View Page Source need the tab).
    /// - Returns: `.supported`, or `.limited` with the reason to show.
    public func support(on engine: BrowserEngineKind, isBrowserTab: Bool = true) -> WebDevToolsSupport {
        switch engine {
        case .cef: chromiumSupport
        case .webkit: webKitSupport(isBrowserTab: isBrowserTab)
        }
    }

    /// Chromium pages are always browser tabs; its DevTools has every panel.
    private var chromiumSupport: WebDevToolsSupport {
        switch self {
        case .togglePerformanceRecording: .limited(.useRecordButton)
        case .takeHeapSnapshot: .limited(.useHeapSnapshotButton)
        case .captureNodeScreenshot: .limited(.useNodeMenu)
        case .copyConsoleLog: .limited(.useConsoleSaveAs)
        default: .supported
        }
    }

    private func webKitSupport(isBrowserTab: Bool) -> WebDevToolsSupport {
        if let panel {
            if panel == .lighthouse { return .limited(.chromiumOnly) }
            return panel.webKitSelector == nil ? .limited(.webKitNoPanelCommand) : .supported
        }
        switch self {
        case .openDocked, .openInWindow, .close, .clearConsole, .emptyCacheAndHardReload, .clearSiteData,
             .toggleCSS, .togglePerformanceRecording, .captureScreenshot, .viewPageSource:
            return .supported
        case .captureFullPageScreenshot:
            return isBrowserTab ? .supported : .limited(.browserTabOnly)
        case .openDockedLeft, .openDockedRight: return .limited(.webKitDockSide)
        case .takeHeapSnapshot: return .limited(.webKitUseTimelines)
        case .captureNodeScreenshot: return .limited(.webKitUseNodeMenu)
        case .copyConsoleLog: return .limited(.useConsoleSaveAs)
        default: return .limited(.chromiumOnly)
        }
    }
}
