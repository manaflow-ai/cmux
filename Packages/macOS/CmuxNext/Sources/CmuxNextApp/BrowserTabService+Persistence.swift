import CmuxNextBrowser
import CmuxNextBrowserHistory
import CmuxNextDaemon
import Foundation
extension BrowserTabService {
    /// `track` for the tab's current model after a page finishes starting after its tab moved.
    func track(_ page: any BrowserTab, tabID: String) {
        if let tab = tabModel(tabID) { track(page, for: tab) }
    }
    /// Writes a typed address to a frontend-owned tab's record when no page writer exists.
    func writeRecordURL(_ url: URL, for tab: TabModel) {
        guard tab.isFrontendOwned, privacy.permitsPersistence(for: tab.id, incognito: isIncognitoTab(tab.id)),
              !ProvisionalTab.isProvisional(surface: tab.surface) else { return }
        let update = update, daemon = daemonForTab(tab), surface = tab.surface, url = url.absoluteString
        recordWrites.enqueue(tab.id) {
            _ = await update(daemon, surface, BrowserRecordUpdate(url: url, title: nil, favicon: .unchanged))
        }
    }
    func untrack(_ key: String) {
        writers.removeValue(forKey: key)?.cancel()
        historyWriters.removeValue(forKey: key)?.cancel()
        historyFetches.removeValue(forKey: key)?.cancel()
        historyStarts.forget(key)
        emulationFollowers.removeValue(forKey: key)?.cancel()
    }
    /// Flushes every page change still waiting out the write-back delay before quit.
    func flushRecords() async {
        await BrowserTabPersistence.flush(records: writers.values.map { { await $0.flushNow() } },
                                          histories: historyWriters.values.map { { await $0.flushNow() } },
                                          recordWrites: recordWrites)
    }
}
