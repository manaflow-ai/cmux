import CmuxNextBrowser
import CmuxNextCompat
import Foundation

/// What a sidebar row shows of a live page (`AppServices.sidebarPageFace`): its title and address (the row's name),
/// its favicon's address, its load phase and its sound.
private nonisolated struct BrowserPageRowFace: Equatable, Sendable {
    var title: String?, url: URL?, faviconURL: URL?, phase: BrowserLoadPhase, muted: Bool, sounding: Bool

    init(_ state: BrowserTabState) {
        (title, url, faviconURL, phase) = (state.title, state.url, state.faviconURL, state.phase)
        (muted, sounding) = (state.isAudioMuted, state.media?.isSounding == true)
    }
}

/// Names the workspace of a live page's tab when what its row shows of the page changes.
///
/// A page's state is one observed value of its engine (CmuxNextBrowser), written by the engine: the app has no write
/// site for a title or a favicon. So the app follows each live page once, from its install to its close
/// (`TabContentCache.browsers`), and says ``WorkspaceRowChanges/changed(tab:)`` for its tab: one registration a live
/// page (a hibernated page has none), where each row that showed the page had one. A load's progress, a scroll report
/// and the other state a row does not show map no row: the stream gives only a face that differs from the last.
final class BrowserPageRowInputs {
    private var follows: [String: Task<Void, Never>] = [:]
    private let rows: WorkspaceRowChanges

    init(rows: WorkspaceRowChanges) { self.rows = rows }

    /// Follows `page`, the page of tab `key`, until ``stop(_:)`` or the next page of that tab.
    func follow(_ page: any BrowserTab, key: String) {
        follows[key]?.cancel()
        follows[key] = Task { [weak page, rows] in
            var armed = false
            for await _ in ObservationStream({ [weak page] in page.map { BrowserPageRowFace($0.state) } }) {
                if armed { rows.changed(tab: key) }
                armed = true
            }
        }
    }

    /// Tab `key`'s page left the cache.
    func stop(_ key: String) { follows.removeValue(forKey: key)?.cancel() }
}
