import AppKit
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextIcons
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
    private let tabImages = TabImageCache()
    let panes: RemoteLayerPanes
    /// Counts each tab's changes of title, icon and badge, for a full-window helper's row, which shows its icon.
    private let looks = ObservedMap<String, Int>(sparse: true)
    let fullWindows: RemoteLayerWindows

    init(services: AppServices) {
        self.services = services
        panes = RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: .keychain(bundleID: Bundle.main.bundleIdentifier ?? "", login: services.loginKeychain)),
                                 ownCode: .of(.main), sourcePolicy: .init(settings: { [weak services] in services?.settings }), helperTabs: RemoteLayerHelperTabs(defaults: .standard))
        fullWindows = RemoteLayerWindows(panes: panes, host: services)
        panes.onSurfaceRequest = { [weak self, weak services] source in
            guard let self, let services else { return }
            _ = self.open(["focus": false], source: source, services: services)
        }
        panes.onTabChange = { [weak self] key in self?.looks[key, default: 0] += 1; self?.services?.paneController(showingTab: key).map { $0.apply($0.snapshot()) } }
        // A helper's notification goes as `cmux notify`'s, on its tab (PROTOCOL.md, "Notifications and badges").
        panes.onNotify = { [weak services] key, name, title, body in guard let services else { return }; let pane = services.paneController(showingTab: key), note = RemoteLayerPanes.notification(name: name, title: title, body: body), surface = pane.flatMap { pane in services.pages.stripID(showing: key, in: pane).flatMap(pane.tab) }?.surface
            (pane?.daemon ?? services.daemon).send("helper notification") { _ = try await $0.notify(title: note.title, body: note.body, surface: surface, source: "cli") } }
        panes.tabLink = { [weak services] in services?.linkText(DeepLink(.tab($0))) }
        panes.isIncognito = { [weak services] key in services.map { $0.pages.isIncognito(key, $0.windows) } ?? true }
        panes.findTabs = RemoteLayerPanes.findTabs(link: services.daemon.cloudAPILink)
        panes.prompt.isPersonEvent = { [person = PersonInputCheck(sources: services.personInput.sources)] in person.isPerson($0) }
        panes.prompt.anchor = { [weak services] in services?.windows.active?.window ?? services?.windows.controllers.first?.window }
        panes.embedded.startIfAsked(whenShown: { services.launchReveal.whenReady(.tabs, orAfter: .seconds(10), $0) }) { [weak services] in services?.windows.controllers.first?.window }
    }

    var page: InternalPageID { .remoteLayer }
    var title: String { panes.defaultTitle }
    var symbol: String { "square.on.square.dashed" }
    var icon: IconName? { .appGeneric } // A helper with no icon of its own: the pack's app icon in the tab's ink, as an app's page shows (the dashed symbol's thin strokes were faint on a light strip).
    func makeView(for key: String, in window: WindowController?) -> NSView { panes.session(for: key).view }
    func title(for key: String) -> String { panes.title(for: key) }
    func route(for key: String) -> String? { panes.route(for: key) }
    func title(forRoute route: String) -> String? { panes.title(forRoute: route) }
    func restore(_ route: String, for key: String) { panes.restore(route, for: key) }
    func tab(_ key: String, is id: String, in store: DaemonStore) { fullWindows.place(key, as: id, in: store) }
    func tabClosed(_ key: String) { fullWindows.close(key); tabImages.remove(key); looks[key] = nil }
    func badgeCount(for key: String) -> Int? { panes.badge(for: key) }
    func tabImage(for key: String) -> TabImage? { tabImages.image(key, panes.icon(for: key)) }
    /// ``tabImage(for:)`` for a sidebar row: read again when tab `key` changes.
    func rowImage(for key: String) -> TabImage? { _ = looks[key]; return tabImage(for: key) }

    /// The pane `remoteLayer.open`'s `pane` names (its id or its resource id), where a window shows it now. One of a workspace no window shows
    /// (`workspace create` makes one in the background) has none: the one daemon that holds it has its model (``DaemonService/uniquePane(_:)``).
    private func mounted(_ key: String, _ services: AppServices) -> PaneController? {
        services.windows.controllers.lazy.compactMap { $0.content?.paneController(key: key) }.first
    }

    /// `remoteLayer.open`'s refusal of a `pane` no workspace has, read before the person is asked; nil when it has a place.
    func target(_ params: [String: Any], services: AppServices) -> [String: Any]? {
        guard let key = params["pane"] as? String, mounted(key, services) == nil, services.machines.daemons.uniquePane(key) == nil else { return nil }
        return RemoteLayerControlMethods.noPane(key)
    }

    /// `remoteLayer.open` with `fullWindow`, its helper admitted. The creation runs over several turns: each keeps the caller's word about the person's view.
    func openWindow(_ source: RemoteLayerHelperSource, focus: Bool, once: RemoteLayerHelperSigner?) async -> [String: Any] {
        // concurrency-allow: an async method always runs in a task, so the binding never sits in the thread's fallback storage
        let reply = await ActionRunScope.$current.withValue(ActionRunScope(origin: ActionRunScope.current?.origin ?? .cli, allowsViewChange: focus)) {
            await fullWindows.open(source, focus: focus, once: once)
        }
        if focus, let id = reply["workspace"] as? String { services?.windows.controllers.first { $0.state.workspaceID == id }?.leaveTopPage() }
        return reply
    }

    /// `remoteLayer.open`, its helper admitted: the tab after the pane's selected tab (a store tab where its daemon holds them); no pane named: the focused one, or beside its dock (``WorkspaceContentController/pageTabPane``).
    /// A pane no window shows gets the tab unselected, nothing focused or raised (as ``MacScreenPageService/open(_:parkedIn:byPerson:)``): the reply says `parked`, so a `focus` it asked for is not dropped unsaid.
    func open(_ params: [String: Any], source: RemoteLayerHelperSource?, services: AppServices) -> [String: Any] {
        let named = params["pane"] as? String, key = LocalPageTab.makeKey(.remoteLayer)
        // One lookup of the daemons' models: the pane a window shows needs none, and the model found serves both its controller and the parked open.
        let shown = named.flatMap { mounted($0, services) }, held = shown == nil ? named.flatMap { services.machines.daemons.uniquePane($0) } : nil
        guard let pane = named == nil ? services.windows.active?.content?.pageTabPane ?? services.windows.controllers.first?.content?.pageTabPane : shown ?? held.flatMap({ services.paneController(for: $0.pane) }) else {
            guard let (daemon, model) = held else { return RemoteLayerControlMethods.noPane(named) }
            panes.prepare(key, source: source)
            if let window = services.windows.active ?? services.windows.controllersActingFirst.first,
               services.pages.openStoreTab(.remoteLayer, in: model, of: daemon, services: services, controller: nil, window: window, focus: false, key: key) != nil { return RemoteLayerControlMethods.parked(key) }
            services.pages.open(.remoteLayer, in: model.id, of: daemon.store, key: key)
            return RemoteLayerControlMethods.parked(key)
        }
        let focus = (params["focus"] as? Bool) == true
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
