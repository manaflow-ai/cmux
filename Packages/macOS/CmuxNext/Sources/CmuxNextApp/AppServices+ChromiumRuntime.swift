import CmuxNextBrowser
import CmuxNextMacScreen

// Chromium on demand (plans/cmux-next/bundle-size-DESIGN.md section 6).
extension AppServices {
    /// Follows the runtime download, and makes every "can Chromium open a
    /// tab?" check that finds the download pending ask for it at user
    /// priority (a tab, the palette or the CLI wanted Chromium now).
    func startChromiumRuntime() {
        let runtime = chromiumRuntime
        runtime.start()
        let browserTabs = cache.browserTabs
        let engineReason = browserTabs.cefUnavailable
        browserTabs.cefUnavailable = { [weak runtime] in
            let reason = engineReason()
            if reason?.isAwaitingDownload == true { runtime?.wanted() }
            return reason
        }
        // Pages' screen shares run in the Screen Sharing helper, under its own grant (CEFPageCapture).
        // task-owner: one directory read at launch, off the main thread; ends on its own
        Task { await Self.pageCaptureHelper()?.install() }
    }

    /// This build's Screen Sharing helper as the browser's page capture helper; nil when the build carries none (pages
    /// then capture in cmux, as before). A directory read: off the main actor.
    @concurrent static func pageCaptureHelper() async -> BrowserCaptureHelper? {
        guard let helper = MacScreenHelper.bundled() else { return nil }
        return BrowserCaptureHelper(name: helper.displayName) { await helper.startPageCapture(channel: $0) }
    }
}
