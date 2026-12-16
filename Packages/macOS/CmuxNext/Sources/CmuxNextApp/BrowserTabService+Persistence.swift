import CmuxNextBrowser
import CmuxNextBrowserHistory
import CmuxNextDaemon
import Foundation

extension BrowserTabService {
    /// `track` for the tab's current model, looked up by id: for a page
    /// that finished starting after the tab moved (its old TabModel is gone).
    func track(_ page: any BrowserTab, tabID: String) {
        if let tab = tabModel(tabID) { track(page, for: tab) }
    }

    /// Writes `url` to `tab`'s record for a tab with no page to write it (a "Chromium unavailable" tab's typed
    /// address), after any earlier such write of the tab; quit's ``flushRecords()`` awaits it. Never an
    /// incognito, stand-in or another frontend's tab.
    func writeRecordURL(_ url: URL, for tab: TabModel) {
        guard tab.isFrontendOwned, privacy.permitsPersistence(for: tab.id, incognito: isIncognitoTab(tab.id)),
              !ProvisionalTab.isProvisional(surface: tab.surface) else { return }
        let update = update, daemon = daemonForTab(tab), surface = tab.surface, previous = recordWrites[tab.id]
        // task-owner: recordWrites; flushRecords awaits it before quit goes on.
        recordWrites[tab.id] = Task {
            await previous?.value
            _ = await update(daemon, surface, BrowserRecordUpdate(url: url.absoluteString, title: nil, favicon: .unchanged))
        }
    }

    /// The page was released: stop writing.
    func untrack(_ key: String) {
        writers.removeValue(forKey: key)?.cancel()
        historyWriters.removeValue(forKey: key)?.cancel()
        historyFetches.removeValue(forKey: key)?.cancel()
        historyStarts.forget(key)
        emulationFollowers.removeValue(forKey: key)?.cancel()
    }

    /// Sends every page change still waiting out the write-back delay, so
    /// the record reopened at relaunch is the page the user last saw.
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
