public import CmuxNextBridge
public import CmuxNextDaemon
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

    private func key(of id: String) -> String? {
        guard id.hasPrefix(LocalBrowserTab.prefix) else { return nil }
        return tabs.all.first { $0.tabs.contains { $0.id == id } }?.pane
    }
}
