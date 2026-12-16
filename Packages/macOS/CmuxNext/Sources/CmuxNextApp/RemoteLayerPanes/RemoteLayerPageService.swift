import AppKit
import CmuxNextAgentPane
import CmuxNextPages
import CmuxNextRemoteLayerPane
import CmuxNextTabs

extension InternalPageID {
    /// An any-content pane: a helper process's window in a pane (Packages/Shared/CmuxRemoteLayerKit/PROTOCOL.md).
    nonisolated static let remoteLayer = InternalPageID(rawValue: "remote-layer")
}

extension RemoteLayerPaneView: InternalPageFocusing { var focusTarget: NSView { self } }

/// Any-content page tabs, the App's side (where tabs open and retitle); the panes are ``RemoteLayerPanes``.
final class RemoteLayerPageService: InternalPageProvider {
    private weak var services: AppServices?
    let panes: RemoteLayerPanes

    /// At launch, so a tab restored in the first frame finds its provider (the control socket starts after it).
    static func bind(_ services: AppServices) { services.pages.register(RemoteLayerPageService(services: services)) }

    init(services: AppServices) {
        self.services = services
        var storage = RemoteLayerHelperApprovals.Storage.keychain(bundleID: Bundle.main.bundleIdentifier ?? "", login: services.loginKeychain)
        #if DEBUG
        if RemoteLayerPanes.testApprovalsEnabled { storage = .memory() }  // campaign only: a test harness's approvals
        #endif
        panes = RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: storage), ownCode: .of(.main))
        panes.onTabChange = { [weak self] key in self?.services?.paneController(showingTab: key).map { $0.apply($0.snapshot()) } }
        // `cmux tab` commands name a store tab by its id, not by the key `helper open` prints (`no tab matches`).
        panes.storeTabID = { [weak services] key in
            guard let services, let pane = services.paneController(showingTab: key),
                  let id = services.pages.stripID(showing: key, in: pane), id.rawValue != key else { return nil }
            return id.rawValue
        }
        panes.prompt.isPersonEvent = { [person = PersonInputCheck(sources: services.personInput.sources)] in person.isPerson($0) }
        panes.prompt.anchor = { [weak services] in services?.windows.active?.window ?? services?.windows.controllers.first?.window }
        panes.embedded.startIfAsked(whenShown: { services.launchReveal.whenReady(.tabs, orAfter: .seconds(10), $0) }) { [weak services] in services?.windows.controllers.first?.window }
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

    func tabImage(for key: String) -> TabImage? { panes.icon(for: key) }

    /// `remoteLayer.open`, its helper admitted: the tab after the pane's selected tab (a store tab where its daemon holds them); no pane named: the focused one, or beside its dock (``WorkspaceContentController/pageTabPane``).
    func open(_ params: [String: Any], source: RemoteLayerHelperSource?, services: AppServices) -> [String: Any] {
        let pane: PaneController? = if let key = params["pane"] as? String {
            services.windows.controllers.lazy.compactMap { $0.content?.paneController(key: key) }.first
        } else {
            services.windows.active?.content?.pageTabPane ?? services.windows.controllers.first?.content?.pageTabPane
        }
        guard let pane else { return ["error": "no pane"] }
        let focus = (params["focus"] as? Bool) == true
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
}
