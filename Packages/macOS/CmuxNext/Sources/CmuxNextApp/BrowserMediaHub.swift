import CmuxNextBrowser
import Observation

/// Every browser tab's media, for the toolbar's media hub (cx-6qwm.2):
/// the tabs whose page script reports media (`BrowserTabState.media`) with
/// an element to control (not `isSoundOnly`), playing first. Reading `sessions` while observing tracks those tabs'
/// states and, through `tabsVersion`, tabs created or closed later. Toolbars read only `toolbar`, never every page.
@Observable
final class BrowserMediaHub {
    /// What every toolbar's media hub button shows, followed page by page (`TabContentCache.mount`).
    @ObservationIgnored let toolbar = BrowserToolbarMediaSummary()
    /// Bumped as browser tabs are created and closed (`TabContentCache.browsers`).
    private(set) var tabsVersion = 0

    func tabsChanged() { tabsVersion &+= 1 }

    func sessions(in cache: TabContentCache) -> [(entry: BrowserEntry, media: BrowserMediaState)] {
        _ = tabsVersion
        return cache.browsers.values
            .compactMap { entry in BrowserToolbarMediaSummary.session(entry.tab.state.media).map { (entry: entry, media: $0) } } // Web Audio: speaker only
            .sorted { first, second in
                first.media.isPlaying != second.media.isPlaying
                    ? first.media.isPlaying : first.entry.tab.id.rawValue < second.entry.tab.id.rawValue
            }
    }
}
