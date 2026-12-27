import CmuxNextBrowser
import CmuxNextChromiumWarmup
import CmuxNextCompat
import CmuxNextSettings
import Observation

// When Chromium is likely (ChromiumWarmup): Chromium tabs and palette entries (with Chromium default, starts after launch; "+" menu in PaneController.contextMenu, default action in SettingsHandlers).
extension ChromiumWarmupEngine {
    static func cef(_ cef: CEFEngine) -> ChromiumWarmupEngine {
        ChromiumWarmupEngine(isAvailable: { [weak cef] in cef?.availability == .available }, isRunning: { [weak cef] in cef?.isRunning ?? false }, preload: { [weak cef] in cef?.preload() }, usedRecently: { [weak cef] in await cef?.usedRecently(within: $0) ?? false }, libraryLoadEnded: { [weak cef] in await cef?.libraryLoadEnded() }, warmStart: { [weak cef] in await cef?.warmStart(reason: $0) }, wantsPageSpareWindow: { [weak cef] in cef?.wantsPageSpareWindow ?? false }, pagesArriving: { [weak cef] in cef?.pagesArriving ?? false }, preparePageSpareWindow: { [weak cef] in cef?.preparePageSpareWindow() ?? false }, prepareSpareWindow: { [weak cef] in cef?.prepareSpareWindow() }, webPageLikely: { [weak cef] in cef?.webPageLikely() }, setSpareWindowNeeded: { [weak cef] in cef?.onSpareWindowNeeded = $0 }, setPagesArrived: { [weak cef] in cef?.onPagesArrived = $0 }, followMemoryPressure: { [weak cef] in cef?.followMemoryPressure($0) })
    }
}
extension AppServices {
    /// Starts the launch preload and the likelihood observers.
    func startChromiumWarmup() {
        let machines = machines
        let preference = cache.browserTabs.preference
        chromiumWarmup.start(defaultIsChromium: { preference.defaultEngine == .chromium }, pagesPending: { [weak cache] in cache?.pendingBrowsers.isEmpty == false }, webTabsOpen: { machines.hasChromiumTab })
        cache.onPagesSettled = { [weak chromiumWarmup] in chromiumWarmup?.pagesSettled() }
        chromiumLikelyObservations.append(Task { [weak self] in
            // A Chromium tab in any window, restored or created elsewhere. While Chromium is the
            // default engine the launch warm start covers every tab (ChromiumWarmup.start), so the
            // walk of every tab, which tracks every tab and re-runs on any tab change, is skipped:
            // only the default engine is read (pl-o-all, O(all) observers).
            for await reason in ObservationStream({ preference.defaultEngine == .chromium ? nil : Self.likelyFromTabs(machines) }) {
                guard let reason else { continue }
                self?.chromiumWarmup.chromiumLikely(reason)
                return
            }
        })
        chromiumLikelyObservations.append(ChromiumPaletteSignal.observe(palette.model, warmup: chromiumWarmup))
    }
    /// Why the open tabs make a Chromium tab likely, nil when they do not.
    static func likelyFromTabs(_ machines: MachineRegistry) -> ChromiumWarmup.Reason? {
        machines.hasChromiumTab ? .restoredTab : nil
    }
}

extension MachineRegistry {
    /// True when any workspace of any machine holds a Chromium tab.
    var hasChromiumTab: Bool {
        allWorkspaces.contains { workspace, _ in
            workspace.screens.contains { screen in
                screen.panes.contains { pane in
                    pane.tabs.contains { $0.browserEngine == BrowserEngineTag.cef.rawValue }
                }
            }
        }
    }
}
