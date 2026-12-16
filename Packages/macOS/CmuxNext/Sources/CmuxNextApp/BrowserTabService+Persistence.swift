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
        let update = update, daemon = daemonForTab(tab), surface = tab.surface, previous = recordWrites[tab.id]
        recordWrites[tab.id] = Task {
            await previous?.value
            _ = await update(daemon, surface, BrowserRecordUpdate(url: url.absoluteString, title: nil, favicon: .unchanged))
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
        for writer in writers.values { await writer.flushNow() }
        // Each page is asked for its scroll position at once, not in turn.
        // task-owner: every flush is awaited before quit goes on.
        let flushes = historyWriters.values.map { writer in Task { await writer.flushNow() } }
        for flush in flushes { await flush.value }
        // Last, and until none is left: quit's run loop still takes input, and an address typed during any of
        // the awaits above or below chains on (or adds) one. The function returns with no suspension after the
        // final check, so no typed address of the flush's time is left behind.
        while let (id, write) = recordWrites.first {
            await write.value
            if recordWrites[id] == write { recordWrites[id] = nil }
        }
    }
}
