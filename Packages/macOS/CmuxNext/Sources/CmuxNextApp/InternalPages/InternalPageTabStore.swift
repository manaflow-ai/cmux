import AppKit
import CmuxNextActions
import CmuxNextBridge
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextIcons
import CmuxNextPages
import CmuxNextSettingsWindow
import CmuxNextTabs
import Observation

/// Internal page tabs and their views; provider registration is observed.
@Observable @MainActor
final class InternalPageTabStore {
    private(set) var providers: [InternalPageID: any InternalPageProvider] = [:]
    private let tabsByPane = ObservedMap<String, [String]>()
    @ObservationIgnored private var views: [String: InternalPageView] = [:]
    @ObservationIgnored let pictures = PageTabPictures()  // the tabs' hover-card pictures
    @ObservationIgnored let closedPictures = ClosedPagePictures() // closed file tabs' last frames, for Reopen Closed Tab
    /// The main window each tab opened in, for its provider's theme scope.
    @ObservationIgnored private(set) var windows: [String: WindowController] = [:]
    /// The daemon tree each pane with page tabs belongs to; watched so the
    /// tabs of a pane closed out of sight close once the tree drops it.
    @ObservationIgnored private var paneStores: [String: DaemonStore] = [:]
    @ObservationIgnored private var watches: [ObjectIdentifier: Task<Void, Never>] = [:]
    /// Go Back (true) or Go Forward (false) from a page view's mouse buttons and swipes.
    @ObservationIgnored var navigate: ((Bool) -> Void)?
    /// Called after a view is built for provider key `key` (`InternalPageHibernation`).
    @ObservationIgnored var onViewBuilt: ((String) -> Void)?
    /// Called when provider key `key` closes (`InternalPageHibernation`).
    @ObservationIgnored var onTabClosed: ((String) -> Void)?
    /// Sends `new-conversation-tab` for a page tab (`page-tabs-v1`) on its
    /// route (`page-tab-route-v1`) in a pane: the created tab and the event
    /// sequence its reply follows. Sends it on the pane's daemon; tests hold it.
    @ObservationIgnored var createStoreTab: @MainActor (PaneID, DaemonService, String, String?, ClientTransactionID, ConversationTabSplit?) async throws
        -> (created: PageTabCreated, sequence: UInt64?) = { pane, daemon, page, route, transaction, split in
        guard let connection = daemon.connection else { throw DaemonError.notConnected }
        let target = try await daemon.store.daemonTarget(pane)
        var request = NewConversationTabRequest(page: page, route: route, pane: target, origin: InternalPageTabStore.createOrigin,
                                                mutationID: UUID().uuidString.lowercased(), transaction: transaction)
        request.split = split // in a new pane right of `pane`, one daemon commit (`conversation-tab-split-v1`)
        let response = try await connection.request(request)
        let created = PageTabCreated(key: response.tabResourceID?.rawValue ?? "surface:\(response.surface.rawValue)",
                                     surface: response.surface)
        // Every event the daemon sent before the reply: the provisional tab settles there.
        return (created, await connection.eventSequence())
    }
    /// Store page tabs: each store (or provisional) tab id and the provider
    /// key its view and state live under.
    @ObservationIgnored private var storeKeys: [String: String] = [:] // written by setKey only: observed per tab, so a shown tab is named again
    private let observedKeys = ObservedMap<String, String>(sparse: true)
    let documentTitles = PageTabDocumentTitles() // file and folder tabs' names
    /// The daemon tree a store tab is in and whether it is this Mac's (the app sets it; tests leave nil).
    @ObservationIgnored var place: @MainActor (TabModel) -> (store: DaemonStore, local: Bool)? = { _ in nil }
    /// The daemon tree each store page tab belongs to.
    @ObservationIgnored private var storeTabStores: [String: DaemonStore] = [:]
    /// Store page tabs a live tree has listed; gone from it, they closed.
    @ObservationIgnored private var seenLive: Set<String> = []

    /// Whether `daemon` keeps a page tab's route (`page-tab-route-v1`).
    func keepsRoutes(_ daemon: DaemonService) -> Bool {
        daemon.supports(DaemonCapability.pageTabRoute.rawValue)
    }

    /// The `origin` of the app's `new-conversation-tab` requests for page tabs.
    static let createOrigin = "cmux-next-page-tab"

    /// Registers the owner of `provider.page`. A second provider of the
    /// same page replaces the first.
    func register(_ provider: any InternalPageProvider) {
        providers[provider.page] = provider
    }

    func provider(_ page: InternalPageID) -> (any InternalPageProvider)? { providers[page] }

    /// Adds a tab of `page` to `paneKey`'s strip after `after` (else at the
    /// end) and returns its id: `key` when the provider made it first (so it
    /// can hold the tab's state before the view exists), else a new one.
    @discardableResult
    func open(_ page: InternalPageID, in paneKey: String, of store: DaemonStore, after: String? = nil,
              window: WindowController? = nil, key: String? = nil) -> String {
        let key = key.flatMap { LocalPageTab.page(of: $0) == page ? $0 : nil } ?? LocalPageTab.makeKey(page)
        var tabs = tabsByPane[paneKey] ?? []
        if let after, let index = tabs.firstIndex(of: after) { tabs.insert(key, at: index + 1) } else { tabs.append(key) }
        tabsByPane[paneKey] = tabs.isEmpty ? nil : tabs
        windows[key] = window
        paneStores[paneKey] = store
        watch(store)
        return key
    }

    func tabIDs(in paneKey: String) -> [String] { tabsByPane[paneKey] ?? [] }

    /// The panes that have page tabs (observes the pane set).
    var paneKeys: [String] { tabsByPane.keys }

    /// The first tab of `page` among `paneKeys`, with its pane.
    func tab(of page: InternalPageID, inPanes paneKeys: some Sequence<String>) -> (pane: String, key: String)? {
        for pane in paneKeys {
            if let key = tabsByPane[pane]?.first(where: { LocalPageTab.page(of: $0) == page }) { return (pane, key) }
        }
        return nil
    }

    /// Every open tab of `page`, by the key its provider knows it by.
    func keys(of page: InternalPageID) -> [String] {
        (tabsByPane.entries.flatMap(\.value) + Set(storeKeys.values).sorted()).filter { LocalPageTab.page(of: $0) == page }
    }

    /// The strip id of `pane`'s tab whose provider key is `key`: the key
    /// itself for an app-only tab, else the store tab's id.
    func stripID(showing key: String, in pane: PaneController) -> StripTabID? {
        if tabIDs(in: pane.paneKey).contains(key) { return StripTabID(key) }
        return pane.pane.tabs.first { storeKeys[$0.id] == key }.map { StripTabID($0.id) }
    }

    func stripItem(_ key: String) -> StripTabItem {
        let page = LocalPageTab.page(of: key), provider = page.flatMap { providers[$0] }
        var item = StripTabItem(id: StripTabID(key), title: tabTitle(provider, key: key, page: page), subtitle: nil,
                                icon: Self.tabIcon(provider, key: key), isBusy: false); item.contentBadgeCount = provider?.badgeCount(for: key); return item
    }

    /// The one name of a page tab: what its page shows now (a followed link, a renamed file), else what its
    /// route names (restored, not shown yet); a path route never reads as the viewer's kind ("Markdown").
    private func tabTitle(_ provider: (any InternalPageProvider)?, key: String?, route: String? = nil, local: Bool = false, page: InternalPageID?) -> String {
        let named = { (title: String?) in title.flatMap { $0.allSatisfy(\.isWhitespace) ? nil : $0 } }
        if key != nil || route == nil, let title = named(provider?.title(for: key ?? "")), title != provider?.title || route == nil { return title } // no key, no route: a page that names itself
        if let route, let title = named(provider?.title(forRoute: route, local: local)) ?? (route.hasPrefix("/") ? DocumentTitleRule.fileName(route) : nil) { return title }
        if let title = named(provider?.title) { return title }
        guard let page, !page.rawValue.allSatisfy(\.isWhitespace) else { return Strings.untitledBrowser }
        return switch page { case .settings: SettingsDeepLink.pageTitle; case .debugSettings: DebugSettingsModel.paneTitle; case .changelog: ChangelogPageStrings.title; default: page.rawValue }
    }

    /// The file or folder store page tab `tab` shows (its hover card's path), nil for none.
    func documentPath(of tab: TabModel) -> String? {
        let path = shownKey(tab).flatMap { key in tab.page.flatMap { providers[InternalPageID(rawValue: $0)]?.route(for: key) } } ?? tab.pageRoute
        return path?.hasPrefix("/") == true ? path : nil
    }

    /// The key a tab's name reads its page by: none for another machine's routed tab, whose page here shows
    /// nothing of its route (no restore: a file or folder of this Mac would stand in for it).
    func shownKey(_ tab: TabModel) -> String? { tab.pageRoute == nil || place(tab)?.local == true ? observedKeys[tab.id] : nil }

    private func setKey(_ id: String, _ key: String?) {
        storeKeys[id] = key
        observedKeys[id] = key
    }

    static func tabIcon(_ provider: (any InternalPageProvider)?, key: String?) -> TabIcon {
        guard let provider else { return .icon(.fileText) }
        return key.flatMap(provider.tabImage(for:)).map(TabIcon.image) ?? provider.icon.map(TabIcon.icon) ?? .symbol(provider.symbol)
    }

    /// The tab's view, made on first show.
    func view(for key: String) -> InternalPageView? {
        if let view = views[key] { return view }
        guard tabsByPane.entries.contains(where: { $0.value.contains(key) }), let page = LocalPageTab.page(of: key),
              let provider = providers[page] else { return nil }
        let content = provider.makeView(for: key, in: windows[key])
        let view = InternalPageView(key: key, page: page, content: content, topBar: provider.makeTopBar(for: key))
        view.navigate = navigate
        views[key] = view
        onViewBuilt?(key)
        return view
    }

    /// `key`'s view: an app-only page tab's, or a store page tab's by its id.
    /// The provider key of store page tab `id`, nil for any other tab.
    func storeKey(of id: String) -> String? { storeKeys[id] }

    /// A machine-qualified action must name the store that owns this provider, not a
    /// different store which happens to contain the same daemon tab id.
    func storeKey(of id: String, in store: DaemonStore) -> String? {
        guard storeTabStores[id] === store else { return nil }
        return storeKeys[id]
    }

    func existingView(_ key: String) -> InternalPageView? { views[key] ?? storeKeys[key].flatMap { views[$0] } }

    /// The page an app-only or store page tab shows.
    func page(ofTab tab: String) -> InternalPageID? {
        LocalPageTab.page(of: tab) ?? storeKeys[tab].flatMap(LocalPageTab.page(of:))
    }

    // MARK: Store page tabs

    /// A store page tab's strip title and icon, from the page it shows.
    func storeTabItem(_ tab: TabModel, page: InternalPageID? = nil) -> (title: String, icon: TabIcon)? {
        guard let page = page ?? tab.page.map(InternalPageID.init(rawValue:)) else { return nil }
        let provider = providers[page], place = place(tab), local = place?.local ?? false
        let title = tabTitle(provider, key: shownKey(tab), route: tab.pageRoute, local: local, page: page), icon = Self.tabIcon(provider, key: shownKey(tab))
        // Tabs of one pane named alike, showing different files or folders, add their folder ("README.md — docs").
        guard let path = documentPath(of: tab), let pane = place?.store.pane(holding: tab), pane.tabs.count > 1 else { return (title, icon) }
        let twins = pane.tabs.compactMap { other in other === tab ? nil : other.page.flatMap { InternalPageID(rawValue: $0) }.flatMap { page in
            documentPath(of: other).flatMap { $0 != path && tabTitle(providers[page], key: shownKey(other), route: other.pageRoute, local: local, page: page) == title ? $0 : nil } } }
        return (twins.isEmpty ? title : DocumentTitleRule.disambiguated(title, path: path, among: Set(twins + [path])), icon)
    }

    /// The view of store page tab `tab` (its `page` source, or `page` for an
    /// app tab, `app-screens-v1`), made on first show under a provider key of
    /// its own. A tab this app did not open shows its route
    /// (`page-tab-route-v1`) only from this Mac's daemon (`local`): another
    /// machine's daemon never names a file or folder for this Mac to read. A closed tab (a strip may ask in the frame after) gets none: it would hold its page and pool host for good.
    func view(forStoreTab tab: TabModel, page: InternalPageID? = nil, in store: DaemonStore, local: Bool = false,
              window: WindowController?) -> InternalPageView? {
        guard let page = page ?? tab.page.map(InternalPageID.init(rawValue:)) else { return nil }
        if storeKeys[tab.id] == nil, let standIn = store.creations.standIn(replacedBy: tab.surface), let key = storeKeys[standIn] { track(tab.id, key: key, in: store, window: nil); seenLive.insert(tab.id) } // a reopened tab's stand-in gave way to it (`ReopenedTabCommand`): the stand-in's view is its view
        if let key = storeKeys[tab.id], let view = views[key] {
            if let window { windows[key] = window } // the tab moved to another window: the same view shows there, and its window follows
            return view
        }
        guard let provider = providers[page], storeKeys[tab.id] != nil || store.liveTreeLists(tab: tab.id) != false else { return nil }
        let key = storeKeys[tab.id] ?? LocalPageTab.makeKey(page)
        // A tab this app did not open (Reopen Closed, relaunch, another app): its route says what it shows.
        if local, storeKeys[tab.id] == nil, let route = tab.pageRoute { provider.restore(route, for: key) }
        track(tab.id, key: key, in: store, window: window)
        seenLive.insert(tab.id) // A pane lists it: the tree has it.
        let content = provider.makeView(for: key, in: windows[key])
        let view = InternalPageView(key: key, page: page, content: content, topBar: provider.makeTopBar(for: key))
        view.navigate = navigate
        views[key] = view
        onViewBuilt?(key)
        let closed = store.closedTab(shownBy: tab.id)?.rawValue, kept = local ? closedPictures.take(closed ?? tab.id) : nil
        if closed != nil || kept != nil { view.pagePlacement.standIn(over: kept?.image, top: kept?.top ?? 0) } // a closed tab comes back (Reopen Closed Tab): it shows now over the picture kept as it closed, or its pane's ground, never the tab before it
        return view
    }

    /// Opens `page` as a store tab after `pane`'s selected tab. The tab and
    /// its view show at once (the store's provisional tab) and keep the
    /// view when the store's tab replaces it. Selects it when `focus`. Nil
    /// when the pane's daemon cannot hold page tabs. A failed creation keeps
    /// the page as an app-only tab. `key` is the provider key to use (a
    /// provider that set up its tab under it first); `created` gets the
    /// store tab's surface once the daemon made it. `requiresSurface` opts out of the app-only
    /// fallback; `failed` it receives the creation error, or nil if the provisional tab was closed.
    func openStoreTab(_ page: InternalPageID, in pane: PaneController, window: WindowController,
                      focus: Bool, key given: String? = nil,
                      created onCreated: (@MainActor (SurfaceID) -> Void)? = nil,
                      failed onFailed: (@MainActor ((any Error)?) -> Void)? = nil, requiresSurface: Bool = false) -> InternalPageView? {
        openStoreTab(page, in: pane.pane, of: pane.daemon, services: pane.services, controller: pane, window: window,
                     focus: focus, key: given, created: onCreated, failed: onFailed, requiresSurface: requiresSurface)
    }

    /// ``openStoreTab(_:in:window:focus:key:created:)`` in model pane `model` of `daemon`. With no
    /// `controller` (a workspace parked off screen, whose new panes have none until it shows) the
    /// tab goes into the model only, and its pane shows it when the workspace shows; `focus` then
    /// selects nothing (a focused show leaves the top page first, which shows the workspace).
    func openStoreTab(_ page: InternalPageID, in model: PaneModel, of daemon: DaemonService, services: AppServices,
                      controller pane: PaneController?, window: WindowController, focus: Bool, key given: String? = nil,
                      created onCreated: (@MainActor (SurfaceID) -> Void)? = nil,
                      failed onFailed: (@MainActor ((any Error)?) -> Void)? = nil, requiresSurface: Bool = false) -> InternalPageView? {
        let store = daemon.store
        let homePlacement = HomeDockOpens.opensBeside(model, services: services)
        // Home's dock alone (taking tabs or not), no caller's placement: made in its new column right of it in one commit, shown in this turn (as a link, #33548).
        let splits = onCreated == nil && pane != nil && ActionRunScope.viewChangeAllowed() && store.isLonePinnedDock(model.handle)
            && [DaemonCapability.conversationTabSplit, .pinnedDockAlone, .splitClientKeys].allSatisfy { daemon.supports($0.rawValue) }
        // A foreground page in Home is selected by its destination placement, never while its
        // provisional tab still belongs to the dock: that would release OutboundTab too early.
        let selectHere = focus && !homePlacement
        // Nothing opens in Home's dock (an app page, a file): without a placement of the caller's, the tab moves beside it.
        let onCreated = onCreated ?? (splits ? nil : HomeDockOpens.placing(model, services: services, focus: focus, then: nil))
        guard let provider = providers[page], daemon.supports(DaemonCapability.pageTabs.rawValue),
              case .connected = store.connectionState else {
            if homePlacement, !splits { HomeDockOpens.cancel(model, services: services) }
            onFailed?(daemon.supports(DaemonCapability.pageTabs.rawValue)
                ? DaemonError.notConnected : DaemonError.missingCapabilities([DaemonCapability.pageTabs.rawValue]))
            return nil
        }
        let provisional = ProvisionalTab()
        let key = given.flatMap { LocalPageTab.page(of: $0) == page ? $0 : nil } ?? LocalPageTab.makeKey(page)
        var snapshot = TabSnapshot(surface: provisional.surface, tabResourceID: ResourceID(rawValue: provisional.id),
                                   kind: .conversation, title: provider.title(for: key), browserRenderer: "frontend")
        // The route goes only to a daemon that keeps it; an older one would drop it.
        let route = daemon.supports(DaemonCapability.pageTabRoute.rawValue) ? provider.route(for: key) : nil
        snapshot.conversation = ConversationTabRef(page: page.rawValue, route: route)
        track(provisional.id, key: key, in: store, window: window)
        let view = InternalPageView(key: key, page: page, content: provider.makeView(for: key, in: window), topBar: provider.makeTopBar(for: key))
        views[key] = view
        onViewBuilt?(key)
        store.onPageTabCreated = { [weak self] provisional, tab in
            self?.storeTabCreated(provisional, as: tab.id, surface: tab.surface)
        }
        let transaction = ClientTransactionID.generate(), column = splits ? ProvisionalPane(holding: snapshot) : nil
        let split = column.map { ConversationTabSplit(direction: .right, paneID: $0.paneID, splitID: daemon.supports(DaemonCapability.splitClientSplitID.rawValue) ? $0.splitID : nil) }
        store.intend(column.map { Intent.splitPane(pane: model.handle, direction: .right, ratio: 0.5, provisional: $0) } ?? .createTab(pane: model.handle, provisional: snapshot), transaction: transaction)
        let content = split != nil && focus ? pane?.workspace : nil, focusIntent = content?.beginFocusIntent()
        content?.focus.expect(.tab(provisional.id), generation: focusIntent) // the new column's tab takes the focus now, then the store's
        if split != nil { pane?.workspace?.applyCurrent() } else if let pane {
            if selectHere {
                pane.selectWhenReported(surface: provisional.surface)
                pane.focusContent()
            } else {
                pane.apply(pane.snapshot())
            }
        }
        // Home kept the provisional tab unselected for placement. If creation fails, its local
        // fallback must still honor a foreground open, unless the person chose something else.
        let fallbackIntent = split != nil ? focusIntent : focus && !selectHere ? pane?.workspace?.beginFocusIntent() : nil
        let create = createStoreTab, handle = model.handle, paneKey = model.id
        services.registry.track(Task { @MainActor [weak self, weak pane] () -> ActionWorkFailure? in
            do {
                let (created, sequence) = try await create(handle, daemon, page.rawValue, route, transaction, split)
                content?.expectFocus(on: created.surface, generation: focusIntent)
                // Closed first (CancelledCreation): nothing moves to the store's tab, nothing is reported.
                if !store.creations.wasCancelled(transaction) { self?.storeTabCreated(provisional.id, as: created.key, surface: created.surface) }
                // The store's tab replaces the provisional one in one step, never beside it.
                ProvisionalTab.created(transaction, surface: created.surface, in: store)
                if let sequence { store.noteSettled(transaction, at: sequence) } else { store.noteSettledAtNextSnapshot(transaction) }
                if !store.creations.wasCancelled(transaction) { onCreated?(created.surface) } else { onFailed?(nil) }
            } catch {
                if homePlacement, !splits { HomeDockOpens.cancel(model, services: services) }
                daemon.logger.error("new-conversation-tab (page) failed: \(String(describing: error), privacy: .public)")
                onFailed?(store.creations.wasCancelled(transaction) ? nil : error)
                if requiresSurface {
                    self?.setKey(provisional.id, nil)
                    self?.storeTabStores[provisional.id] = nil
                    self?.forget(key)
                } else if !store.creations.wasCancelled(transaction) {
                    self?.keepAsLocalTab(provisional.id, key: key, page: page, in: paneKey, controller: pane, store: store, window: window,
                                        focus: fallbackIntent.map { pane?.workspace?.focus.state.generation == $0 } == true)
                }
                store.rejectIntent(transaction)
            }
            return nil
        })
        return view
    }

    /// The store created provisional page tab `provisional` as `real` on
    /// `surface` (its reply or its echo, whichever came first): the view
    /// and the selection move to it.
    func storeTabCreated(_ provisional: String, as real: String, surface: SurfaceID) {
        guard provisional != real, let key = storeKeys[provisional] else { return }
        if let store = storeTabStores[provisional] { track(real, key: key, in: store, window: nil) } else { setKey(real, key) }
        // The provisional id resolves until the tree drops it.
        seenLive.insert(provisional)
        for pane in windows[key]?.content?.panes.values.map({ $0 }) ?? [] where pane.stripModel.selectedID?.rawValue == provisional { pane.selectWhenReported(surface: surface) }
    }

    /// The store refused provisional page tab `id`: its page stays, as an
    /// app-only tab in `pane` holding the same view, selected if it was or its still-current
    /// foreground Home open deferred selection to placement.
    private func keepAsLocalTab(_ id: String, key: String, page: InternalPageID, in paneKey: String, controller pane: PaneController?,
                                store: DaemonStore, window: WindowController, focus: Bool) {
        setKey(id, nil)
        storeTabStores[id] = nil
        seenLive.remove(id)
        // The pane went meanwhile: nothing holds the page.
        guard store.liveTreeLists(pane: paneKey) != false else {
            if !storeKeys.values.contains(key) { forget(key) }
            return
        }
        let selected = pane?.stripModel.selectedID?.rawValue == id
        open(page, in: paneKey, of: store, after: id, window: window, key: key)
        guard let pane else { return }
        pane.apply(pane.snapshot())
        if selected || focus { reveal(key, in: pane) }
    }

    /// Lets the view of every store page tab `store` listed and lists no
    /// longer go (closed here or on another client).
    func closeGoneStoreTabs(in store: DaemonStore) {
        guard store.liveTabListRevision != nil else { return }
        for (id, owner) in storeTabStores where owner === store {
            if store.liveTreeLists(tab: id) == true {
                seenLive.insert(id)
            } else if seenLive.contains(id) {
                seenLive.remove(id)
                if let key = storeKeys[id], let next = store.tab(inPlaceOfStandIn: id), storeKeys[next.id] == nil { track(next.id, key: key, in: store, window: nil); seenLive.insert(next.id) } // a reopened tab's stand-in gave way to its tab before a pane asked for that tab's view: the view is that tab's
                storeTabStores[id] = nil
                guard let key = storeKeys[id] else { continue }
                setKey(id, nil)
                guard !storeKeys.values.contains(key) else { continue }
                let filePage = !ProvisionalTab.isProvisional(id) && LocalPageTab.page(of: key).map { [InternalPageID.markdown, .editor].contains($0) } == true // a stand-in that went is no closed tab
                closedPictures.keep(filePage ? views[key] : nil, of: id) { [weak self] in self?.forget(key) } // a file tab's page is pictured before its view goes, for Reopen Closed Tab (`ClosedPagePictures`)
            }
        }
        forgetUnusedStores()
    }

    private func track(_ id: String, key: String, in store: DaemonStore, window: WindowController?) {
        setKey(id, key)
        storeTabStores[id] = store
        if let window { windows[key] = window }
        watch(store)
        (LocalPageTab.page(of: key).flatMap { providers[$0] } as? any DaemonTabPage)?.tab(key, is: id, in: store)
    }

    /// The tab closed: drop its view and tell its provider.
    func close(_ key: String) {
        for (pane, tabs) in tabsByPane.entries where tabs.contains(key) {
            let rest = tabs.filter { $0 != key }
            tabsByPane[pane] = rest.isEmpty ? nil : rest
        }
        forget(key)
        forgetUnusedStores()
    }

    /// The pane closed: close every page tab it listed.
    func closePane(_ paneKey: String) {
        for key in tabsByPane.removeValue(forKey: paneKey) ?? [] { forget(key) }
        forgetUnusedStores()
    }

    /// Closes the page tabs of every pane `store` no longer lists, once it
    /// is connected with a live tree.
    func closeGonePanes(in store: DaemonStore) {
        // The panes this store tracks, each by lookup: never the session's pane set.
        let gone = paneStores.filter { $0.value === store && store.liveTreeLists(pane: $0.key) == false }.map(\.key)
        for paneKey in gone { closePane(paneKey) }
    }

    // MARK: Idle hibernation

    /// Every provider key that currently holds a live `InternalPageView`.
    var residentViewKeys: [String] { Array(views.keys) }

    /// The live view for provider key `key`, if resident.
    func residentView(forProviderKey key: String) -> InternalPageView? { views[key] }

    /// Resolves an app-only key or daemon tab id to its resident provider key, if any.
    func providerKey(forTabKey key: String) -> String? {
        if views[key] != nil { return key }
        return storeKeys[key].flatMap { views[$0] != nil ? $0 : nil }
    }

    /// Every tab id (store tab id(s), else the app-only key itself) mapped to provider key `key`.
    func tabKeys(forProviderKey key: String) -> [String] {
        let mapped = storeKeys.compactMap { $0.value == key ? $0.key : nil }
        return mapped.isEmpty ? [key] : mapped
    }

    /// True when provider key `key` holds a hidden view whose provider opted into hibernation.
    func canHibernate(providerKey key: String) -> Bool {
        guard let view = views[key], let page = LocalPageTab.page(of: key), let provider = providers[page] else { return false }
        guard !(view.window != nil && !view.isHiddenOrHasHiddenAncestor) else { return false }
        return provider.canHibernateView(for: key)
    }

    /// Releases the hidden view for provider key `key` while keeping its tab strip entry, store
    /// mapping, window association, route, and hover picture intact so the next show rebuilds it.
    @discardableResult
    func hibernateView(forProviderKey key: String, displace: (String) -> Void = { _ in }) -> Bool {
        guard canHibernate(providerKey: key), let view = views[key], let page = LocalPageTab.page(of: key),
              let provider = providers[page] else { return false }
        for tabKey in tabKeys(forProviderKey: key) { displace(tabKey) }
        guard views[key] === view, !(view.window != nil && !view.isHiddenOrHasHiddenAncestor) else { return false }
        views[key] = nil
        view.removeFromSuperviewDetachingSubviews()
        provider.releaseViewForHibernation(key)
        (view.content as? PageWebView)?.close()
        return true
    }

    private func forget(_ key: String) {
        views.removeValue(forKey: key)?.removeFromSuperviewDetachingSubviews() // never a page leaving its hierarchy in a dealloc
        windows[key] = nil
        pictures.forget(key)
        onTabClosed?(key)
        if let page = LocalPageTab.page(of: key) { providers[page]?.tabClosed(key) }
    }

    private func watch(_ store: DaemonStore) {
        let id = ObjectIdentifier(store)
        guard watches[id] == nil else { return }
        // task-owner: stored in watches; cancelled once the store has no page tabs
        watches[id] = Task { [weak self] in
            // One observed value: the tab-list revision changes when a tab or a pane comes, goes or moves.
            for await live in ObservationStream({ store.liveTabListRevision }) where live != nil {
                guard let self else { return }
                self.closeGonePanes(in: store)
                self.closeGoneStoreTabs(in: store)
            }
        }
    }

    private func forgetUnusedStores() {
        paneStores = paneStores.filter { tabsByPane[$0.key] != nil }
        let used = Set((Array(paneStores.values) + Array(storeTabStores.values)).map { ObjectIdentifier($0) })
        for id in watches.keys where !used.contains(id) { watches.removeValue(forKey: id)?.cancel() }
    }
}

/// The store tab a page tab's `new-conversation-tab` created.
struct PageTabCreated: Sendable, Equatable {
    var key: String
    var surface: SurfaceID
}
