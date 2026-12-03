import CmuxNextBrowser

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
        browserTabs.cefUnavailable = { [weak runtime, secondCopy = environment.secondCopy] in
            if secondCopy { return .profileInUse }  // another copy holds the profile (CEFSecondCopy)
            let reason = engineReason()
            if reason?.isAwaitingDownload == true { runtime?.wanted() }
            return reason
        }
    }
}
