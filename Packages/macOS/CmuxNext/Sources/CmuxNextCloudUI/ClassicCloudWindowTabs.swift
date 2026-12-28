public import CmuxNextBridge
public import CmuxNextDaemon
public import CmuxNextDaemonService
import CmuxNextWakeups
public import Foundation

/// The browser tabs a window keeps in a Classic machine's panes. The machine's daemon keeps none (``LocalBrowserTabs``), so
/// the Cloud v1 tree reads, shows and closes them here.
@MainActor
public struct ClassicCloudWindowTabs {
    let tabs: LocalBrowserTabs
    /// What a tab's page shows now; nil: it has no page yet.
    let page: (_ tab: String) -> (title: String?, url: URL?)?
    let pane: (_ key: String, _ machine: String) -> PaneModel?
    let reveal: (PaneModel, _ tab: String) -> Void
    /// Closes the tab as its strip would; false: its pane is not mounted.
    let closeMounted: (PaneModel, _ tab: String) -> Bool
    let release: (_ tab: String) -> Void

    public init(tabs: LocalBrowserTabs, page: @escaping (String) -> (title: String?, url: URL?)?, pane: @escaping (String, String) -> PaneModel?,
                reveal: @escaping (PaneModel, String) -> Void, closeMounted: @escaping (PaneModel, String) -> Bool, release: @escaping (String) -> Void) {
        (self.tabs, self.page, self.pane) = (tabs, page, pane)
        (self.reveal, self.closeMounted, self.release) = (reveal, closeMounted, release)
    }

    /// The workspace the pane's pages open in: the one beside the docks (`id`; nil: the window has none), never the pane's own
    /// dock, which is what the window shows once the pane was clicked.
    public static func stage<Content>(_ id: String?, of mounted: [Content], shown: Content?, id key: (Content) -> String) -> Content? {
        mounted.first { key($0) == id } ?? shown
    }

    /// The window's own tabs of the pane keyed `key`, by the names its strip shows; empty: none yet.
    public func listed(in key: String) -> [ClassicCloudController.WindowTab] {
        tabs[key].map { tab in
            let shown = page(tab.id), title = shown?.title ?? ""
            return .init(id: tab.id, name: title.isEmpty ? shown?.url?.host() ?? tab.url?.host() ?? "" : title)
        }
    }

    /// Shows tab `id` in its workspace; false: no window tab has that id.
    public func show(_ id: String, on machine: String) -> Bool {
        guard let pane = key(of: id).flatMap({ pane($0, machine) }) else { return false }
        reveal(pane, id)
        return true
    }

    /// Closes tab `id`, its pane mounted or not; false: no window tab has that id.
    public func close(_ id: String, on machine: String) -> Bool {
        guard let key = key(of: id) else { return false }
        if let pane = pane(key, machine), closeMounted(pane, id) { return true }
        tabs[key].removeAll { $0.id == id }
        release(id)
        return true
    }

    /// A new pane right of `pane`, for a page of the window's own: the machine keeps no pane without a terminal, so the new one
    /// has a shell beside the page. `open` gets it once it is on screen; nil: it could not be made, and the page opens here.
    public static func split<Pane>(_ pane: PaneModel, on daemon: DaemonService, mounted: @escaping (PaneModel) -> Pane?, open: @escaping (Pane?) -> Void) {
        Task { // task-owner: one click, bounded by the daemon's reply and the deadline below
            var made: Pane?
            do {
                guard let connection = daemon.connection else { throw ClassicCloudController.gone }
                let surface = try await connection.split(pane.handle, direction: .right).surface, store = daemon.store
                let shown = { store.tab(surface: surface).flatMap { store.pane(holding: $0) }.flatMap(mounted) }
                await ObservationDeadline(owner: "classic-cloud.split").until({ shown() != nil }, limit: .seconds(10))
                made = shown()
            } catch {
                daemon.logger.error("classic split for a page failed: \(String(describing: error), privacy: .public)")
            }
            open(made)
        }
    }

    private func key(of id: String) -> String? {
        guard id.hasPrefix(LocalBrowserTab.prefix) else { return nil }
        return tabs.all.first { $0.tabs.contains { $0.id == id } }?.pane
    }
}
