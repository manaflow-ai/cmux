import CmuxNextActions
import CmuxNextCompat
import CmuxNextControl
import CmuxNextPalette
import CoreGraphics
import Foundation
import Observation

/// Search Tabs over the App's mirror (plans/cmux-next/tab-search.md): every
/// open tab on every connected machine, in every window, workspace, screen
/// and pane; recency from the location trail; closed tabs from the
/// closed-items log. The rows come from the same mapping `tabs.search`
/// uses (`TabSearchEntries`), over a topology built now. Reads only; every
/// change goes through the owner's existing path (Close Tab, Reopen, the
/// closed-items log).
final class AppTabSearchSource: TabSearchSource {
    private unowned let services: AppServices
    /// Reused while Search Tabs is visible (and across unchanged opens); reset on staleness or
    /// stream termination while hidden so closed `WorkspaceModel` trees are never retained.
    private(set) var cache = ControlWorkspaceInfoCache()

    private struct Revision: Equatable {
        var tabs: UInt64
        var favicons: Int
    }

    init(services: AppServices) {
        self.services = services
        cache.onStale = { [weak self] in self?.resetCacheIfHidden() }
    }

    func resetCache() {
        cache = ControlWorkspaceInfoCache()
        cache.onStale = { [weak self] in self?.resetCacheIfHidden() }
    }

    private func resetCacheIfHidden() {
        guard !(services.palette.isVisible && services.palette.model.currentPageID == PalettePageSpec.tabSearchID) else { return }
        resetCache()
    }

    func tabSearchEntries() -> [TabSearchEntry] {
        TabSearchEntries.entries(ControlSnapshotPublisher.topology(services, cache: cache),
                                 TabSearchFactsBuilder.facts(services, cache: cache))
    }

    /// The topology as of now: the control snapshot's, built first when stale; without a started publisher, built whole.
    static func topology(_ services: AppServices) -> ControlTopology {
        services.apps.controlRouter?.snapshots.freshOnMain()?.topology ?? ControlSnapshotPublisher.topology(services)
    }

    func focusTab(id: String) {
        guard services.revealTab(id) else { return services.registry.refuse(TabSearchAppStrings.tabGone) }
    }

    func closeTab(id: String) {
        guard services.registry.perform("closeTab", invocation: ActionInvocation(target: ActionTargetRef(kind: .tab, id: id))) else {
            return services.registry.refuse(TabSearchAppStrings.tabGone)
        }
    }

    func reopenClosedTab(id: String) {
        HistoryRestorer(services: services).reopen(closedID: id)
    }

    func forgetClosedTab(id: String) {
        guard let entry = DaemonClosedHistory.entry(DaemonClosedHistory.daemonID(fromHistoryID: id) ?? id, in: services) else { return }
        let closed = DaemonClosedHistory.entries([.tab], in: services)
        for close in TabSearchFactsBuilder.forgotten(entry, among: closed, { ($0.item, $0.daemon.machineID) }) {
            DaemonClosedHistory.delete(close, services: services)
        }
    }

    /// An open browser tab's favicon on this Mac: its live page's, else its record's (never an
    /// incognito tab's record), as the strip and sidebar draw it.
    func favicon(for entry: TabSearchEntry) -> CGImage? {
        guard !entry.isClosed, entry.machine == nil else { return nil }
        let incognito = services.cache.browserTabs.isIncognitoTab(entry.id)
        let record = incognito ? nil : services.machines.local.store.tab(id: entry.id)?.faviconURL
        return services.browserFavicon(key: entry.id, recordFavicon: record)?.cgImage
    }

    /// The closed-tab feed's change signal: it fires after every change to
    /// the mirrored tabs (every machine's structure) and to the daemons'
    /// closed items, and when a favicon lands.
    func changes() -> AsyncStream<Void> {
        guard let changes = services.closedTabs?.changes else { return AsyncStream { $0.finish() } }
        // The revision at subscribe time, read now: a change that lands
        // before the observing task starts is still delivered.
        let favicons = services.favicons
        let subscribed = Revision(tabs: changes.revision, favicons: favicons.revision)
        // A change is a signal, not data: the newest one is enough.
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let task = Task { @MainActor [weak self] in // task-owner: cancelled by continuation.onTermination
                defer { self?.resetCacheIfHidden() }
                var last = subscribed
                for await revision in ObservationStream({ Revision(tabs: changes.revision, favicons: favicons.revision) })
                where revision != last {
                    last = revision
                    continuation.yield()
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
