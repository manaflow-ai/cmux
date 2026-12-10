import AppKit
import CmuxNextPages
import CmuxNextRemoteLayerPane
import Foundation

extension InternalPageID {
    /// An any-content pane: a helper process's window in a pane (Packages/Shared/CmuxRemoteLayerKit/PROTOCOL.md).
    nonisolated static let remoteLayer = InternalPageID(rawValue: "remote-layer")
}

extension RemoteLayerPaneView: InternalPageFocusing {
    var focusTarget: NSView { self }
}

/// Any-content page tabs, the app's side: where tabs open, close and retitle. The panes themselves are
/// ``RemoteLayerPanes`` (CmuxNextRemoteLayerPane); a tab's route names its helper, so a reopened or relaunched tab
/// shows the same helper, paused until the person starts it.
final class RemoteLayerPageService: InternalPageProvider {
    private weak var services: AppServices?
    let panes = RemoteLayerPanes()

    init(services: AppServices) {
        self.services = services
        panes.onTitle = { [weak self] key in
            guard let pane = self?.services?.paneController(showingTab: key) else { return }
            pane.apply(pane.snapshot())
        }
    }

    var page: InternalPageID { .remoteLayer }
    var title: String { panes.defaultTitle }
    var symbol: String { "square.on.square.dashed" }

    func makeView(for key: String, in window: WindowController?) -> NSView { panes.session(for: key).view }
    func title(for key: String) -> String { panes.title(for: key) }
    func route(for key: String) -> String? { panes.route(for: key) }
    func title(forRoute route: String) -> String? { panes.title(forRoute: route) }
    func restore(_ route: String, for key: String) { panes.restore(route, for: key) }
    func tabClosed(_ key: String) { panes.close(key) }

    /// `remoteLayer.open`: the tab after the pane's selected tab, a store tab where the pane's daemon holds page tabs.
    func open(_ params: [String: Any], services: AppServices) -> [String: Any] {
        let source: RemoteLayerHelperSource?
        do { source = try RemoteLayerPanes.source(params, appBundle: Bundle.main.bundleURL) } catch { return ["error": "\(error)"] }
        let pane: PaneController? = if let key = params["pane"] as? String {
            services.windows.controllers.lazy.compactMap { $0.content?.paneController(key: key) }.first
        } else {
            services.windows.active?.focusedPane ?? services.windows.controllers.first?.focusedPane
        }
        guard let pane else { return ["error": "no pane"] }
        let focus = (params["focus"] as? Bool) != false
        let key = LocalPageTab.makeKey(.remoteLayer)
        panes.prepare(key, source: source)
        let window = services.windowController(showing: pane)
        if focus { window?.leaveTopPage() }
        if let window, services.pages.openStoreTab(.remoteLayer, in: pane, window: window, focus: focus, key: key, created: nil) != nil {
            return ["tab": key]
        }
        services.pages.open(.remoteLayer, in: pane.paneKey, of: pane.daemon.store, after: pane.stripModel.selectedID?.rawValue, window: window, key: key)
        pane.apply(pane.snapshot())
        if focus { services.pages.reveal(key, in: pane) }
        return ["tab": key]
    }

    func state(tab: String?) -> [String: Any] { panes.state(tab: tab) }

    #if DEBUG
    func debug(_ params: [String: Any]) -> [String: Any] { panes.debug(params) }
    #endif
}
