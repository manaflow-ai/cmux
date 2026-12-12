import AppKit
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextBrowserHistory
import CmuxNextBrowserTabs
import CmuxNextDaemon
import CmuxNextDesignTokens
import CmuxNextMacScreen
import CmuxNextNowPlaying
import CmuxNextPages
import CmuxNextRemoteLocalhostService
import CmuxNextSettings
import CmuxNextTabs
import CmuxNextWakeups
/// Tabs a page asks for: a link opened in a new tab (Cmd-click, middle
/// click, `target=_blank` handled as a URL), a popup or `window.open` that
/// needs its opener (the engine already created the page), and
/// `window.close()`, an extension selecting a tab (`chrome.tabs.update`),
/// and the page context menu (the cmux link, image and selection rows of
/// both engines, `BrowserHitMenu`; then Chromium's remaining items,
/// extension `chrome.contextMenus` included, and the cmux page actions).
/// New tabs land in the opener's pane on the opener's
/// engine: `window.opener` and the page's cookies live in one engine, and
/// the opener is Chromium unless someone chose WebKit. They go next to the
/// opener in Chrome's order (`openers`).
final class BrowserPageRequests: BrowserTabDelegate {
    weak var services: AppServices? {
        didSet {
            nowPlaying.follow(services)
            sidebarNowPlaying.follow(sessions: { [weak self] in self?.services.map { s in s.cache.pageRequests.media.sessions(in: s.cache).map { NowPlayingSession(tab: $0.entry.tab.id, media: $0.media) } } ?? [] },
                                     tab: { [weak self] id in self?.services?.cache.browsers.values.first { $0.tab.id == id }?.tab })
            sidebarNowPlaying.allowsPictureInPicture = { [weak self] in PictureInPictureHandlers.isEnabled(self?.services) }
            // A popup panel's page gets the same rows, acting for its opener's tab.
            services?.popups.hitItems = { [weak self] target, openerKey in self?.hitItems(for: target, tab: openerKey) ?? [] }
            // A popup window's omnibar suggests from its page's profile, as a tab's does.
            services?.popups.suggestionEngine = { [weak self] page in self?.services?.cache.suggestionEngine(forPage: page) }
            // A reopened tab restores one history, not two (cx-d0d.11).
            services?.cache.browserTabs.restoredInMemory = { [weak self] tab, engine in self?.closedHistories.takeRestored(tab, engine: engine) ?? false }
            // The Downloads list a relaunch shows keeps ended downloads (cx-d0d.72).
            if services != nil, downloads.history == nil {
                downloads.history = BrowserDownloadHistory.forApplication(bundleIdentifier: Bundle.main.bundleIdentifier)
                // task-owner: one read at startup; the list holds nothing it could race with but this run's rows
                Task { [downloads] in await downloads.restore() }
            }
            // A tab an agent-driven page opens is agent-driven from birth,
            // marked before its page exists (no rebuild on the agent's first
            // touch, no saved password filled), as its adopted pages are.
            openers.inheritsFromOpener = { [weak self] child, opener, foreground in
                guard let services = self?.services, let tab = services.locateTab(surface: opener) else { return }
                if foreground, let made = services.locateTab(surface: child), let pane = services.locateTab(model: made)?.1 { services.paneController(for: pane)?.state?.selection.closeRule.linkOpened(in: pane.id) } // no close opener (TabCloseSelection.linkOpened)
                CloudChatFocus.inheritBoundTab(child: child, openerTabID: tab.id, services: services)
                guard services.cache.agentDrivenTabs.contains(tab.id) else { return }
                services.cache.markAgentDriven(surface: child, session: services.cache.agentMarks.sessions[tab.id]) // its visits name its opener's session
                if let key = services.locateTab(surface: child)?.id, services.cache.existingBrowser(key) != nil {
                    services.cache.markAgentDriven(key, session: services.cache.agentMarks.sessions[tab.id])
                }
            }
        }
    }
    /// Every download of both engines, with a notice when one ends.
    let downloads = BrowserDownloadList()
    /// Every tab's media, for the toolbar's media hub.
    let media = BrowserMediaHub()
    /// The playing tab in macOS Now Playing and on the media keys.
    let nowPlaying = BrowserNowPlaying()
    /// The playing tab for the sidebar's Now Playing card (cx-ouoxo).
    let sidebarNowPlaying = BrowserTabsNowPlaying()
    /// cmux's own music player (cx-imt2i, a preview feature).
    let music = MusicPlayer()
    /// What the Now Playing card shows and drives: the player while it plays, else the playing tab,
    /// else another app that plays (Spotify, Music: macOS Now Playing, cmux's own entries left out)
    /// while `sidebar.nowPlaying.otherApps` is on (off by default: only what plays in cmux).
    private(set) lazy var sidebarSources = NowPlayingSources(
        player: music, tabs: sidebarNowPlaying, system: SystemNowPlaying.bundled(),
        otherApps: { [weak self] in self?.services?.settings?.snapshot.nowPlaying.otherApps ?? NowPlayingSettings.otherAppsDefault })
    /// Whether the Now Playing card is put away (its x, Hide, Hide Until Relaunch; u2437), for every window's sidebar.
    let nowPlayingCard = NowPlayingCardDismissal()
    /// Where a page's new tab goes next to its opener.
    let openers = BrowserTabOpeners()
    /// Background tabs whose title changed (the strip's unread dot).
    let titleAttention = BrowserTitleAttention()
    /// Command-clicked links' texts, their background tabs' titles while they load.
    let linkTitles = BrowserLinkTitles()
    /// Closed tabs' histories, for Reopen Closed Tab.
    let closedHistories = ClosedBrowserHistories()
    /// Pages created by an engine for a daemon tab that is still being
    /// created, by the new tab's surface. `TabContentCache` takes them.
    private var adoptions: [SurfaceID: any BrowserTab] = [:]
    /// The wait of a background tab's page for its daemon tab's record (``mountPage(on:daemon:)``).
    private var pageMounts: [SurfaceID: ObservationDeadline] = [:]
    /// Adopted pages that closed before their daemon tab existed (an
    /// extension's chrome.tabs.remove right after chrome.tabs.create).
    /// Weak: a page closed by its user (already uninstalled) lands here too
    /// and must not be kept alive.
    private var closedBeforeAdoption: [WeakPage] = []
    /// Daemon tabs to close when they appear: their page closed first.
    private var closeOnArrival: Set<SurfaceID> = []
    /// Tabs whose Chromium store is a Cloud machine's proxy (`browser.tab.open`).
    let proxiedTabs = ProxiedBrowserTabs()

    /// Proxy and approval tabs require Chromium's guarded routing, including approvals for this Mac.
    /// Loading their URLs directly in WebKit would bypass the callback and machine checks.
    func staysOffThisMacLocalhost(_ key: String) -> Bool {
        proxiedTabs.isProxied(key) || services?.remoteLocalhost.boundMachine(ofTab: key) != nil || services?.remoteLocalhost.isSignInApprovalTab(key) == true
    }

    /// Site settings of `site`, a site whose automatic-downloads setting
    /// blocked a download in tab `tab` (its profile's store). One path for
    /// the notice's button and `browser.download.openBlockedSiteSettings`.
    @discardableResult
    func openBlockedSiteSettings(site: String, tab: String) -> Bool {
        guard let chrome = services?.cache.existingBrowser(tab)?.chrome else { return false }
        chrome.pageInfo.showSiteSettings(origin: site)
        return true
    }

    /// Whether the newest blocked download's tab is still open.
    var canOpenLatestBlockedSiteSettings: Bool {
        downloads.latestBlocked.flatMap { services?.cache.existingBrowser($0.tab) } != nil
    }

    /// A row of the DevTools divider or of the Back and Forward menus: the palette's action on this tab
    /// (Developer Tools, Go Back or Forward to…), so the row and the palette run one handler. The row
    /// stands in for its page as a right-click on the page does (`implied`). Where the action does not
    /// run (the active window's focus is elsewhere, the tab is not adopted yet, the feature is off),
    /// the row acts on its page itself, as it did before. False for any other intent.
    private func runMenuRow(_ intent: BrowserTabIntent, of page: any BrowserTab) -> Bool {
        let id: ActionID, implied: ActionContext, arguments: [String: ActionValue], direct: () -> Void
        switch intent {
        case .devTools(let command):
            id = ActionID(rawValue: command.actionID); implied = [.browserFocused, .webViewFocused]; arguments = [:]
            direct = { if let placement = command.placement { (page as? any BrowserDevToolsHosting)?.performDevTools(placement) } }
        case .goToHistoryEntry(let offset):
            id = "browser.goToHistoryEntry"; implied = .browserFocused; arguments = ["entry": .string(String(offset))]
            direct = { (page as? any BrowserBackForwardListing)?.goToEntry(offset: offset) }
        default:
            return false
        }
        if let services, let key = services.cache.key(of: page) {
            var invocation = ActionInvocation(target: ActionTargetRef(kind: .tab, id: key), arguments: arguments)
            invocation.keyContext = services.registry.context.union(implied)
            if services.registry.perform(id, invocation: invocation) { return true }
        }
        direct()
        return true
    }

    /// A page the undo toast hid: its close ends the hide (true: nothing else
    /// to do), its activate restores it. Its own method so browserTab(_:didRequest:)
    /// stays inside the type-check budget (cmux#74058: 582 ms against 500 ms).
    private func undoToastTookIntent(_ page: any BrowserTab, _ intent: BrowserTabIntent) -> Bool {
        guard let key = services?.cache.key(of: page), let undo = services?.closedTabs?.undoToasts else { return false }
        if case .close = intent, undo.pageHides.pageClosed(key) {
            undo.pageClosing.end(key)
            return true
        }
        if case .activate = intent { undo.pageHides.restore(key) }
        return false
    }

    /// The page's right-click menu. This and addDownload are their own methods so
    /// browserTab(_:didRequest:) stays inside the type-check budget (cmux#74058).
    private func presentContextMenu(_ request: BrowserContextMenuRequest, of page: any BrowserTab, key: String,
                                    pane: PaneModel, services: AppServices) {
        let leading = hitItems(for: request.target, tab: key)
        // WebKit shows its own menu: the rows go into it.
        if let insert = request.insertLeading { return insert(leading) }
        let target = ActionTargetRef(kind: .tab, id: key)
        let host = services.registry.makeContextMenu(for: .browserPage, target: target,
                                                     entries: services.registry.browserPageAfterEngineMenu,
                                                     implied: .browserFocused)
        let extra = BrowserProfileLinkMenu.items(for: request.target.linkURL, target: ActionTargetRef(kind: .pane, id: pane.id), machineID: services.daemon(for: pane).machineID,
                                                 services: services) + ActionRegistry.foldersLast(host.items + PageShareMenu.items(for: page.state.url))
        host.removeAllItems()
        // The engine's menu holds the page rows: Customize Menu… ends it as it ends every whole menu.
        // The engine's menu puts a separator before the extra rows; one more only after rows of ours.
        let customize = services.registry.customizeMenuItem(for: .browserPage).map { extra.isEmpty ? [$0] : [NSMenuItem.separator(), $0] } ?? []
        services.contextMenus.present(request, in: page.contentView, leading: leading, extra: extra + customize, leavingOut: BrowserContextMenuItem.leftOutChromiumRows)
    }

    private func addDownload(_ item: BrowserDownload, key: String, services: AppServices) {
        downloads.add(item, tab: key, keep: !services.cache.browserTabs.isIncognitoTab(key)) { [weak services] notice in
            guard let services, let entry = services.cache.existingBrowser(key) else { return }
            // A finished download opens the Downloads popup under the tab's
            // button, as Chrome's bubble does; the notice is for a tab not on screen.
            if notice.finished, BrowserToolbarHandlers.showDownloads(for: entry, services: services, finished: true) { return }
            let chrome = entry.state
            // A blocked download offers the blocking site's Site
            // settings, where its automatic-downloads choice changes
            // (the same path as browser.download.openBlockedSiteSettings).
            let action = notice.siteSettingsOrigin.map { origin -> (title: String, run: () -> Void) in
                (title: BrowserHitStrings.siteSettings, run: { [weak self] () -> Void in _ = self?.openBlockedSiteSettings(site: origin, tab: key) })
            }
            chrome.showNotice(notice.text, action: action)
        }
    }

    /// A new page the intent asks for (a link, a page Chromium made): true when
    /// it opened one. Its own method, as cloudChatTookIntent, so
    /// browserTab(_:didRequest:) stays inside the type-check budget (cmux#74058).
    private func openRequested(_ intent: BrowserTabIntent, from page: any BrowserTab, engine: String, profile: String?,
                               pane: PaneModel, opener openerTab: TabModel) -> Bool {
        switch intent {
        case .openURL(let url, .newWindow): openInNewWorkspace(url, opener: page)
        case .adoptTab(let child, .newWindow): openInNewWorkspace(child.state.url, adopting: child, opener: page)
        case .openURL(let url, .linkPlacement): openOnRight(url: url, adopting: nil, engine: engine, profile: profile, from: pane, opener: openerTab.surface)
        case .adoptTab(let child, .linkPlacement): openOnRight(url: child.state.url, adopting: child, engine: engine, profile: profile, from: pane, opener: openerTab.surface)
        case .openURL(let url, let disposition): open(url: url, adopting: nil, engine: engine, profile: profile, in: pane, opener: openerTab.surface, background: disposition == .backgroundTab)
        case .adoptTab(let child, let disposition): open(url: child.state.url, adopting: child, engine: engine, profile: profile, in: pane, opener: openerTab.surface, background: disposition == .backgroundTab)
        default: return false
        }
        return true
    }

    private func cloudChatTookIntent(_ intent: BrowserTabIntent, of page: any BrowserTab, key: String, services: AppServices,
                                     profile: String?, pane: PaneModel, opener openerTab: TabModel) -> Bool {
        CloudChatFocus.handleBoundIntent(intent, openerKey: key, page: page, services: services, place: { [weak self] url, disposition, child in
            guard let self else { return child.close() }
            if disposition == .linkPlacement { self.openOnRight(url: url, adopting: child, engine: BrowserEngineTag.cef.rawValue, profile: profile, from: pane, opener: openerTab.surface) }
            else { self.open(url: url, adopting: child, engine: BrowserEngineTag.cef.rawValue, profile: profile, in: pane, opener: openerTab.surface, background: disposition == .backgroundTab) }
        })
    }

    func browserTab(_ page: any BrowserTab, didRequest intent: BrowserTabIntent) {
        // A popup panel's page: the panel handles it (window.close closes
        // the panel), except links it opens in tabs (its opener's pane).
        if let services, services.popups.handle(page, intent) { return }
        if undoToastTookIntent(page, intent) { return }
        if let services, services.cache.key(of: page) == nil {
            if case .close = intent {
                // Not installed yet: its daemon tab is still being created.
                return pageClosedBeforeAdoption(page)
            }
            if case .rerouteStore(let url) = intent { (page as? CEFTab)?.rememberPendingReroute(url); return }
        }
        if runMenuRow(intent, of: page) { return }
        guard let services, let key = services.cache.key(of: page) ?? services.popups.openerKey(of: page),
              let (openerTab, pane) = services.locateTabOnAnyMachine(key) else {
            // The opener is gone: nowhere to show a new page.
            switch intent {
            case .adoptTab(let child, _), .openPopup(let child, _): child.close()
            default: break
            }
            return
        }
        route(intent, from: page, key: key, opener: openerTab, pane: pane, services: services)
    }

    /// browserTab(_:didRequest:) once the page's tab and pane are known. Its own
    /// method so each half stays inside the type-check budget (cmux#74058).
    private func route(_ intent: BrowserTabIntent, from page: any BrowserTab, key: String, opener openerTab: TabModel,
                       pane: PaneModel, services: AppServices) {
        // A page an agent drives passes that on to the pages it makes (an OAuth popup must not get a saved password
        // filled either), and they open behind it: never a new workspace, a panel or a selection (fromAgentDrivenPage).
        var intent = intent
        if services.cache.agentDrivenTabs.contains(key) {
            if case .adoptTab(let child, _) = intent { child.takeOpenersAgentMark() } else if case .openPopup(let child, _) = intent { child.takeOpenersAgentMark() }
            guard let behind = intent.fromAgentDrivenPage else { return }
            intent = behind
        }
        if case .adoptTab(let child, _) = intent { siteEngines.keepsOpener(child) } // `window.opener` lives in one engine
        // Chromium's password manager asked for as a new tab (an omnibar
        // modified commit) is cmux's Passwords page (ChromiumPageRoute). A tab
        // Chromium makes itself (`.adoptTab`) has no URL yet here.
        if case .openURL(let url, let disposition) = intent, ChromiumPageRoute(url) == .passwordsPage {
            try? ChromiumPageRouter.showPasswords(services, focus: disposition != .backgroundTab)
            return
        }
        let engine = page.engineKind.daemonEngine.rawValue
        // A page's new tabs stay in its browser profile (its cookies, and the
        // store an engine-made child page already uses).
        let profile = services.cache.tabModel(key).map(services.browserProfiles.profileID(ofTab:))
        if cloudChatTookIntent(intent, of: page, key: key, services: services, profile: profile, pane: pane, opener: openerTab) { return }
        linkTitles.noteLink(of: intent, from: page)
        if openRequested(intent, from: page, engine: engine, profile: profile, pane: pane, opener: openerTab) { return }
        switch intent {
        case .openURL, .adoptTab:
            break // openRequested
        case .close:
            services.registry.perform("closeTab", invocation: ActionInvocation(target: ActionTargetRef(kind: .tab, id: key)))
        case .activate:
            services.paneController(for: pane)?.select(StripTabID(key), source: .intent)
        case .contextMenu(let request):
            presentContextMenu(request, of: page, key: key, pane: pane, services: services)
        case .notice(let text):
            services.cache.existingBrowser(key)?.state.showNotice(text)
        case .download(let item):
            addDownload(item, key: key, services: services)
        case .rerouteStore(let url):
            services.cache.reroute(key, to: url)
        case .openLocalFile(let url):
            // A page's navigation is not the user choosing the file: it shows
            // read only outside the roots the user chose.
            if let reason = services.viewers.openFile(url, in: services.paneController(for: pane), userChose: false) {
                services.cache.existingBrowser(key)?.state.showNotice(reason)
            }
        case .openPopup(let child, let request):
            openPopup(child, request: request, openerKey: key, pane: pane)
        case .unhandledKey(let pageKey):
            services.keyRouter.routePageKey(pageKey, from: page)
        case .webNotification(let notification):
            services.notifications.postWebNotification(notification, surface: openerTab.surface)
        case .verificationPageWaiting:
            services.verificationAutofill.pageWaiting(page)
        case .designMode(let message):
            services.designMode.receive(message, from: page)
        case .protectedMediaUnavailable(let media):
            drm.failed(page, media)
        case .devTools, .goToHistoryEntry, .unhandledEscape, .resizePopup:
            break
        case .takeFocus:
            services.focusAddressBarAfterPage(key)
        }
    }

    /// Moves to WebKit for a protected media failure or a site rule (`BrowserDRMFallbackMover`, AppServices+BrowserDRMFallbackHost.swift).
    private(set) lazy var drm = BrowserDRMFallbackMover(mode: { BrowserDRMFallback(variant: VariantSwitch.browserDRMFallback.current) }) { [weak self] in self?.services }

    /// `browser.siteEngines` for the pages a Chromium tab reaches after it opens (Spotify typed on the New Tab page, #45018; a link into it).
    private(set) lazy var siteEngines = drm.siteFollower()

    /// `url` in a WebKit tab right after tab `key` (its browser profile, `notice`), once per tab; the tab then closes.
    func reopenInWebKit(_ key: String, url: URL, background: Bool, notice: String) {
        guard let services, let (tab, pane) = services.locateTabOnAnyMachine(key), let controller = services.paneController(for: pane) else { return }
        services.cache.browserTabs.noteProtectedMediaReopen(tab)
        let machine = services.cache.browserTabs.daemon(for: tab).machineID
        controller.newBrowserTab(url: url, engine: BrowserEngineTag.webkit.rawValue, background: background, profile: services.browserProfiles.profileID(ofTab: tab),
                                 notice: notice, opener: tab.surface) { [weak services] _ in
            services?.registry.perform("closeTab", invocation: ActionInvocation(target: ActionTargetRef(kind: .tab, id: key), origin: .script).onMachine(machine)) // replaced: never asks
        }
    }

    /// The link, image and selection rows for a right-click on the page of
    /// tab `key`.
    func hitItems(for target: BrowserContextMenuTarget, tab key: String) -> [NSMenuItem] {
        guard let services else { return [] }
        return BrowserHitMenu.items(for: target, tab: ActionTargetRef(kind: .tab, id: key), registry: services.registry,
                                    searchEngine: services.cache.suggestionEngine.resolver.searchEngine.name)
    }

    /// Routes `chrome`'s modified omnibar commits to ``openFromOmnibar``;
    /// a typed commit in the tab itself ends link-tab opener relations
    /// (``BrowserTabOpeners/typedNavigation(onNewTabPageAtEnd:)``).
    func routeOmnibarOpens(of chrome: BrowserChromeTabState, page: any BrowserTab) {
        chrome.onOpenURL = { [weak self, weak page] url, disposition in
            guard let page else { return }
            self?.openFromOmnibar(url, disposition, page: page)
        }
        chrome.onTypedCommit = { [weak self, weak page] in
            guard let self, let page else { return }
            openers.typedNavigation(onNewTabPageAtEnd: isNewTabPageAtEnd(page))
            siteEngines.typedCommit(page)
            if let (key, pane) = home(of: page) { services?.paneController(for: pane)?.state?.selection.closeRule.typedNavigation(in: key, pane: pane.id) }
        }
    }

    /// `page` shows a New Tab page and is the last tab of its pane.
    private func isNewTabPageAtEnd(_ page: any BrowserTab) -> Bool {
        guard BrowserNewTabPage.isNewTabPage(page.state.url), let (key, pane) = home(of: page) else { return false }
        return pane.tabs.last?.id == key
    }
    private func home(of page: any BrowserTab) -> (String, PaneModel)? { services.flatMap { services in services.cache.key(of: page).flatMap { key in services.locateTab(key).map { (key, $0.1) } } } } // `page`'s tab key and the pane that lists it: the one lookup of both typed-navigation rules

    /// The omnibar's modified commit (Cmd-Return, Shift-Cmd-Return,
    /// Option-Return, Shift-Return, a modified suggestion click) takes the
    /// same path as the page's own links: the opener's pane, engine and
    /// browser profile. Shift-Return opens a new window with a new
    /// workspace that holds the tab (cmux windows hold workspaces).
    func openFromOmnibar(_ url: URL, _ disposition: OmnibarDisposition, page: any BrowserTab) {
        // A pairing link (or a search for one) never loads anywhere: Mac Screen says why.
        if let refusal = MacScreenPages.pairingLinkRefusal(for: url.absoluteString) {
            services?.registry.refuse(refusal)
            return
        }
        switch disposition {
        case .currentTab:
            // The host's own pages and routed chrome:// pages, as a plain Return does.
            if let key = services?.cache.key(of: page), services?.cache.existingBrowser(key)?.state.loadOverride?(url) == true { return }
            page.load(url)
        case .newBackgroundTab: browserTab(page, didRequest: .openURL(url, .backgroundTab))
        case .newForegroundTab: browserTab(page, didRequest: .openURL(url, .foregroundTab))
        case .newWindow: browserTab(page, didRequest: .openURL(url, .newWindow))
        }
    }

    /// `url` (or `child`, a page the engine already made) in a new
    /// workspace that holds one browser tab on the opener's engine and
    /// browser profile: in a new window, else in `window` (the active one
    /// when nil), pinned to `room` when given. An incognito opener, or one
    /// on another machine, opens a foreground tab next to it instead: the
    /// new workspace would leave its profile or its machine.
    func openInNewWorkspace(_ url: URL?, adopting child: (any BrowserTab)? = nil, opener page: any BrowserTab,
                            newWindow: Bool = true, window: String? = nil, room: ProfileID? = nil) {
        guard let services, let key = services.cache.key(of: page), let tab = services.cache.tabModel(key) else {
            child?.close()
            return
        }
        let browserTabs = services.cache.browserTabs
        let daemon = services.machines.daemon(forTab: tab)
        guard browserTabs.isAvailable(on: daemon), daemon === services.activeDaemon, !browserTabs.isIncognitoTab(key), services.remoteLocalhost.boundMachine(ofTab: key) == nil else {
            if let child { return browserTab(page, didRequest: .adoptTab(child, .foregroundTab)) }
            if let url { browserTab(page, didRequest: .openURL(url, .foregroundTab)) }
            return
        }
        let engine = page.engineKind.daemonEngine.rawValue
        let choice = Self.choice(adopting: child, inherited: engine, browserTabs: browserTabs)
        let profile = services.browserProfiles.profileID(ofTab: tab)
        let address = child == nil ? (url?.absoluteString ?? "about:blank") : BrowserNewTabPage.blankURL
        WorkspaceHandlers.show(.browser(WorkspaceFirstBrowserTab(url: address, engine: choice.engine, profileID: profile), profile: room) { [weak self] _, created in
            await browserTabs.opened(choice, created.surface, on: daemon)
            if let child { await self?.adopt(child, surface: created.surface, on: daemon) }
        }, services: services, newWindow: newWindow, window: window)
    }

    /// A sized popup opens in a popup window of its own, placed from the
    /// window that shows its opener (else the active window); it is never a
    /// daemon tab.
    private func openPopup(_ child: any BrowserTab, request: BrowserPopupRequest, openerKey: String, pane: PaneModel) {
        guard let services else { child.close(); return }
        let owner = services.windows.controllers.first { $0.content?.pane(for: pane.handle) != nil }
        guard let window = (owner ?? services.windows.active)?.window else {
            child.close()
            return
        }
        services.popups.open(child, request: request, from: window, openerKey: openerKey)
    }

    /// A click mapped to `linkPlacement` (`browser.links.*`): where every link goes (``LinkOpener``,
    /// `layout.linkPlacement`), the pane right of the page's pane, else a new split there. The page keeps
    /// showing: kept in its own pane (Same Pane, a page already the side pane) it is a background tab after
    /// the opener, as in Chrome (user 2026-12-01). The opener's engine and browser profile carry over, an
    /// engine-made child page is adopted (`window.opener` kept); with the pane off screen, a background tab.
    private func openOnRight(url: URL?, adopting child: (any BrowserTab)?, engine: String, profile: String?, from pane: PaneModel,
                             opener: SurfaceID) {
        guard let services, let source = services.paneController(for: pane) else {
            return open(url: url, adopting: child, engine: engine, profile: profile, in: pane, opener: opener, background: true)
        }
        // A refusal closes an adopted child itself (PaneBrowserTabOpener).
        services.linkOpener.open(from: source, kind: .browser) { target, placed in
            if target === source, placed == nil {
                self.open(url: url, adopting: child, engine: engine, profile: profile, in: pane,
                          opener: opener, background: true)
                return true
            }
            return target.newBrowserTab(url: url, inherited: engine, adopting: child, background: placed != nil, profile: profile,
                                       opener: target === source ? opener : nil, then: placed)
        }
    }

    private func open(url: URL?, adopting child: (any BrowserTab)?, engine: String, profile: String?, in pane: PaneModel,
                      opener: SurfaceID, background: Bool) {
        guard let services else { child?.close(); return }
        // `browser.enabled` off: no same-pane reuse (a cmux tab must not swallow a web link); the pane's opener routes it.
        let enabled = BrowserAvailability(enabled: services.cache.browserTabs.browserEnabled()).allows(url?.absoluteString)
        if enabled, !background, let url, reuseExistingTab(url, in: pane, engine: engine, profile: profile) { // a background tab is always new, as in Chrome
            child?.close() // the engine's duplicate of the page the pane already shows
            return
        }
        if let controller = services.paneController(for: pane) {
            controller.newBrowserTab(url: url, inherited: engine, adopting: child, background: background, profile: profile,
                                     opener: opener)
            return
        }
        guard enabled else {
            child?.close()
            if let url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") { LinkRouter.shared.open(url, in: .system) }
            else { services.registry.refuse(MiscHandlerStrings.browserOff) }
            return
        }
        // The opener's pane is not on screen (its page is kept alive).
        let browserTabs = services.cache.browserTabs
        guard browserTabs.isAvailable(in: pane) else { child?.close(); return }
        let choice = Self.choice(adopting: child, inherited: engine, browserTabs: browserTabs)
        let address = url?.absoluteString ?? "about:blank", openers = openers
        services.registry.track(Task { [weak self] in
            do {
                let surface = try await openers.open(opener, foreground: !background, in: pane, browserTabs: browserTabs) { after in
                    try await browserTabs.open(choice, in: pane, url: address, profile: profile, activate: !background, after: after)
                }
                let daemon = self?.services?.daemon(for: pane)
                if let child { self?.adopt(child, surface: surface, on: daemon) } else if background { self?.mountPage(on: surface, daemon: daemon) }
                return nil
            } catch {
                child?.close()
                return "new-frontend-browser-tab: \(error)"
            }
        })
    }

    /// The engine for a page-requested tab: the child's own engine when the
    /// engine already made the page, else the opener's (with the fallback).
    static func choice(adopting child: (any BrowserTab)?, inherited: String?, browserTabs: BrowserTabService) -> BrowserEngineChoice {
        if let child { return BrowserEngineChoice(engine: child.engineKind.daemonEngine, inherited: true) }
        if case .open(let choice) = browserTabs.resolve(requested: nil, inherited: inherited) { return choice }
        return BrowserEngineChoice(engine: .webkit)
    }

    /// `page` belongs to the daemon tab on `surface`. When that tab's page
    /// was already created (the tree arrived before the create reply), the
    /// adopted page replaces it.
    func adopt(_ page: any BrowserTab, surface: SurfaceID, on daemon: DaemonService? = nil) {
        guard let services else { page.close(); return }
        if let index = closedBeforeAdoption.firstIndex(where: { $0.page === page }) {
            // The page closed while its tab was created: no ghost tab.
            closedBeforeAdoption.remove(at: index)
            return closeDaemonTab(on: surface)
        }
        if let tab = services.locateTab(surface: surface), services.cache.existingBrowser(tab.id) != nil {
            services.cache.replacePage(of: tab, with: page)
        } else {
            adoptions[surface] = page
            mountPage(on: surface, daemon: daemon)
        }
    }

    /// The page of the browser tab on `surface` joins its tab as soon as the tab's record exists, not when the tab
    /// is first shown: an engine's page (`adoptions`) that loads already, else a new page of the record's address.
    /// A background tab then loads now, as in Chrome, and its strip item and record follow the load (the spinner,
    /// then its title and favicon); it never reads "New Tab" (Lawrence 2026-12-02: a Command-click's tab showed
    /// its bare address, then New Tab, and loaded nothing a person could see until it was selected). A hidden page
    /// loads at its engine's background priority and takes no focus.
    /// `daemon`: the machine whose pane holds the tab (a surface id is its daemon's own), the local one by default.
    func mountPage(on surface: SurfaceID, daemon: DaemonService? = nil) {
        guard let store = (daemon ?? services?.daemon)?.store else { return }
        if let tab = store.tab(surface: surface) { return mount(tab) }
        pageMounts.removeValue(forKey: surface)?.cancel()
        let wait = ObservationDeadline(owner: "BrowserPageRequests.pageMount")
        pageMounts[surface] = wait
        // task-owner: `wait` (cancelled with its surface's adoption or a newer wait); event-driven (Observation).
        // Weak: a wait keeps neither the store nor this object past their app (a closed window, a test's teardown).
        // A tab whose record never comes (closed or refused first) is not waited for past 30 s.
        Task { @MainActor [weak self, weak store] in
            await wait.until({ [weak store] in _ = store?.tabListRevision; return store?.tab(surface: surface) != nil }, limit: .seconds(30))
            // Only the surface's current wait (an adoption or a newer wait cancelled this one) ends and mounts.
            guard let self, pageMounts[surface] === wait, pageMounts.removeValue(forKey: surface) != nil, let tab = store?.tab(surface: surface) else { return }
            mount(tab)
        }
    }

    private func mount(_ tab: TabModel) {
        guard let services, tab.kind == .browser else { return }
        titleAttention.awaitsFirstTitle(tab.id)
        _ = services.cache.browser(for: tab, loadInBackground: true)
    }

    /// Selects the live browser tab of `pane` that ``BrowserTabMatch`` picks for `url` (#17444); never for a background open.
    private func reuseExistingTab(_ url: URL, in pane: PaneModel, engine: String, profile: String?) -> Bool {
        guard let services else { return false }
        let rule = BrowserTabMatch(url: url, engine: engine, profile: profile)
        guard let match = rule.first(in: pane.tabs.lazy.filter { $0.kind == .browser }.compactMap { tab in
            services.cache.existingBrowser(tab.id).map { BrowserTabMatch.Candidate(id: tab.id, engine: tab.browserEngine,
                profile: services.browserProfiles.profileID(ofTab: tab), shown: $0.tab.state.url ?? tab.url.flatMap(URL.init(string:))) }
        }), let page = services.cache.existingBrowser(match.id)?.tab else { return false }
        if rule.navigates(match) { page.load(url) }
        guard let controller = services.paneController(for: pane) else { return true }
        controller.select(StripTabID(match.id), source: .intent)
        controller.focusContent()
        return true
    }

    /// The page made for daemon tab `tab` before it appeared, else a
    /// restored WebKit page for a reopened tab with a saved history (cx-d0d.59).
    func takeAdoption(for tab: TabModel) -> (any BrowserTab)? {
        if let page = adoptions.removeValue(forKey: tab.surface) { pageMounts.removeValue(forKey: tab.surface)?.cancel(); return page }
        // A person's new tab (a stand-in) is never a reopen: no closed tab's history (#37384).
        guard tab.browserEngine != BrowserEngineTag.cef.rawValue, !ProvisionalTab.isProvisional(surface: tab.surface),
              let services, services.machines.daemon(forTab: tab).isLocal,
              !staysOffThisMacLocalhost(tab.id) else { return nil }
        let cache = services.cache, profile = cache.browserProfile?(tab.id) ?? .default
        guard let state = closedHistories.claim(tab.url, profile: profile, chromium: false, tab: tab.id) else { return nil }
        let page = cache.webKit.makeWebKitTab(profile: profile)
        if !page.restore(state), let url = tab.url.flatMap(URL.init(string:)) { page.load(url) }
        return page
    }

    /// True once for a daemon tab whose page closed before it appeared; the
    /// caller shows nothing for it and ``closeTab(_:)`` removes it.
    func claimCloseOnArrival(_ surface: SurfaceID) -> Bool {
        closeOnArrival.remove(surface) != nil
    }

    func closeTab(_ key: String) {
        services?.registry.perform("closeTab", invocation: ActionInvocation(target: ActionTargetRef(kind: .tab, id: key)))
    }

    private func pageClosedBeforeAdoption(_ page: any BrowserTab) {
        if let surface = adoptions.first(where: { $0.value === page })?.key {
            adoptions[surface] = nil
            pageMounts.removeValue(forKey: surface)?.cancel()
            closeDaemonTab(on: surface)
        } else {
            closedBeforeAdoption.removeAll { $0.page == nil || $0.page === page }
            closedBeforeAdoption.append(WeakPage(page: page))
        }
    }

    private func closeDaemonTab(on surface: SurfaceID) {
        if let tab = services?.locateTab(surface: surface) {
            closeTab(tab.id)
        } else {
            closeOnArrival.insert(surface)
        }
    }
}
