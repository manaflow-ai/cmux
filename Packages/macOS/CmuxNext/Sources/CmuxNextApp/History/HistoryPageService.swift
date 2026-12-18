import AppKit
import CmuxNextActions
import CmuxNextAgentActivity
import CmuxNextBookmarks
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextBrowserTabs
import CmuxNextBrowserAutomation
import CmuxNextDaemon
import CmuxNextHistory
import CmuxNextMacScreen
import CmuxNextRemoteView
import CmuxNextRemoteViewSessions
import CmuxNextScreenshots
import CmuxNextStash
import Foundation
import os
#if DEBUG
import CmuxNextRemoteBrowser
#endif
/// Opens `cmux://history` (plans/cmux-next/history.md 5.1). The page is a
/// browser tab whose record URL is `cmux://history`, so it survives relaunch
/// like any tab; the React page reads the daemon's history module itself.
final class HistoryPageService {
    private unowned let services: AppServices
    /// The Stashed page's stashes (stash-v1), History's sibling page.
    private(set) lazy var stash = StashService(host: stashHost)
    private(set) lazy var stashHost = StashAppHost(services)

    init(services: AppServices) {
        self.services = services
    }

    /// Selects the active window's history tab, else opens one beside the
    /// focused tab (or in it, when that tab is a blank page).
    func open() {
        guard let window = services.windows.active else { return services.registry.refuse(RefusalStrings.noWindowOpen) }
        for pane in window.content?.panes.values.map({ $0 }) ?? [] {
            if let tab = pane.pane.tabs.first(where: { $0.url.flatMap(URL.init(string:))?.isHistoryPage == true }) {
                pane.select(StripTabID(tab.id))
                return
            }
        }
        guard let pane = window.focusedPane else { return }
        if let tab = pane.selectedTab, tab.kind == .browser, let page = services.cache.existingBrowser(tab.id)?.tab,
           BrowserNewTabPage.isNewTabPage(page.state.url) {
            services.cache.showAppPage(URL.historyPage, in: tab)
            return
        }
        pane.newBrowserTab(url: URL.historyPage)
    }
}

extension TabContentCache {
    /// The native page for a browser record whose URL is `cmux://history`,
    /// `cmux://bookmarks`, `cmux://agent-activity` or `cmux://remote-view`
    /// (nil otherwise). Remote records never get here
    /// (`recordURL` keeps only web pages for them).
    func appPage(for tab: TabModel, url: URL?) -> BrowserEntry? {
        guard let page = makeAppPage(url, for: tab) else { return nil }
        let entry = install(page, for: tab.id)
        browserTabs.track(page, for: tab)
        return entry
    }

    /// History wiring of a new page: a reload is not a visit, that is a page
    /// for a tab its connection found already there (relaunch, daemon
    /// restart) or a page this process made for the tab before (hibernation
    /// wake, engine switch). A tab created later, by anyone, records its
    /// first visit. Typing an app page address (`cmux://history`,
    /// `cmux://bookmarks`, or `chrome://history`, `chrome://bookmarks`:
    /// `ChromiumPageRouter`) into the address bar shows that page.
    func serveAppPages(_ entry: BrowserEntry, key: String) {
        guard let services = pageRequests.services else { return }
        let installedBefore = !services.history.installedPageKeys.insert(key).inserted
        if let tab = tabModel(key), installedBefore || services.machines.daemon(forTab: tab).store.restoredTabIDs.contains(key) {
            entry.state.markRestored(tab.url.flatMap(URL.init(string:)))
        }
        entry.state.loadOverride = { [weak self, weak state = entry.state] typed in
            // chrome://history shows cmux's page; chrome://settings opens Settings and nothing loads here.
            // cmux://mac-screen opens the Mac Screen tab beside this one (nil: nothing loads here).
            guard let url = ChromiumPageRouter.routed(typed, services: services, in: services.paneController(listing: key)) else {
                state?.chrome?.addressBar.showPageURL()
                return true
            }
            // A Mac Screen pairing link typed or pasted in the address bar: link pairing is
            // gone, so it is refused with a word; it never loads or searches (it carried a secret).
            if let refusal = MacScreenPages.pairingLinkRefusal(for: url.absoluteString) {
                state?.chrome?.addressBar.showPageURL()
                services.registry.refuse(refusal)
                return true
            }
            guard Self.isAppPage(url) else { return false }
            // Never load a cmux page address in the engine (WebKit cancels it without a word).
            guard let self, let tab = tabModel(key) else { return true }
            // Typed in the address bar (or a bookmark a person opened).
            if RemoteViewTabRecord.matches(url) { services.remoteViewPages.confirm(key, url: url) }
            showAppPage(url, in: tab)
            return true
        }
    }

    /// A person's own Open Desktop made the remote view tab `key` for `url`: that tab, and only
    /// that one, is theirs (#29208). A page already made for it (asking for Connect) is made
    /// again, connected; one the tab left for another address is not touched.
    func personOpenedRemoteView(_ key: String, url: URL, scope: ActionRunScope?) {
        guard let services = pageRequests.services else { return }
        let tab = tabModel(key)
        // A tab that already left the record keeps no approval it could use if the record came back.
        if let tab, tab.url != url.absoluteString { return }
        services.remoteViewPages.confirm(key, url: url, scope: scope)
        guard RemoteViewPageService.isPersonInput(scope), browsers[key] != nil, let tab else { return }
        showAppPage(url, in: tab)
    }

    /// Replaces a page with the app page at `url`.
    func showAppPage(_ url: URL, in tab: TabModel) {
        guard let page = makeAppPage(url, for: tab) else { return }
        swapPage(tab.id, with: page)
    }

    static func isAppPage(_ url: URL?) -> Bool {
        url?.isHistoryPage == true || url?.isBookmarkPage == true || AgentActivityPageAddress.matches(url)
            || ScreenshotsPageAddress.matches(url) || VaultPageAddress.matches(url)
            || RemoteViewTabRecord.matches(url) || isRemoteBrowserPage(url) || MachineBrowserRecord.matches(url)
    }

    /// A development remote tab record (`cmux://remote-browser`).
    static func isRemoteBrowserPage(_ url: URL?) -> Bool {
        #if DEBUG
        RemoteBrowserTabRecord.matches(url)
        #else
        false
        #endif
    }

    private func makeAppPage(_ url: URL?, for tab: TabModel) -> (any BrowserTab)? {
        guard Self.isAppPage(url), let services = pageRequests.services else { return nil }
        let key = tab.id
        let engine: BrowserEngineKind = tab.browserEngine == BrowserEngineTag.cef.rawValue ? .cef : .webkit
        let profile = browserProfile?(key) ?? .default
        // A machine's own record (cx-2cob), before the loopback dev record of the same host.
        if let record = url.flatMap(MachineBrowserRecord.init(url:)) {
            return MachineBrowserPages(cache: self).makePage(record, key: key, engine: engine, profile: profile)
        }
        #if DEBUG
        if let url, RemoteBrowserTabRecord.matches(url) {
            return RemoteBrowserPages.makePage(url: url, key: key, profile: profile, services: services)
        }
        #endif
        if AgentActivityPageAddress.matches(url) {
            let page = services.agentActivityPage.makePage(key: key, engine: engine, profile: profile)
            page.onNavigate = { [weak self] target in self?.leaveAppPage(key, to: target) }
            return page
        }
        if ScreenshotsPageAddress.matches(url) {
            let page = services.screenshotsPage.makePage(key: key, engine: engine, profile: profile)
            page.onNavigate = { [weak self] target in self?.leaveAppPage(key, to: target) }
            return page
        }
        if let url, RemoteViewTabRecord.matches(url) {
            let pages = services.remoteViewPages
            let source = pages.source(for: key, url: url, isLocal: services.machines.daemon(forTab: tab).isLocal)
            let decision = RemoteViewTabPolicy().decide(record: RemoteViewTabRecord(url: url), source: source)
            let upstreamPermissions = RemoteUpstreamPermissionsProvider { [weak services] kind in
                guard let services else { return false }
                if kind == .screen {
                    await services.macScreenPages.hubHost.share.requestAndWait(screenRecording: true)
                    return services.macScreenPages.hubHost.share.screenRecordingGranted
                }
                return await SystemUpstreamPermissions().request(kind)
            }
            let page = RemoteViewPageTab(
                id: BrowserTabID(rawValue: key), engine: engine, profile: profile, url: url, decision: decision,
                closeTab: { [weak self] in self?.pageRequests.closeTab(key) },
                connect: { [weak self] confirmedURL in
                    // The Connect button: a person confirmed this record (view mode).
                    pages.confirm(key, url: confirmedURL)
                    guard let self, let tab = tabModel(key) else { return }
                    showAppPage(confirmedURL, in: tab)
                },
                cloudRd: { _ in nil },
                displayName: RemoteViewTabRecord(url: url).flatMap { $0.cloudDesktop ? services.machines.cloudMachineBadge(machine: $0.host) : nil },
                personInput: nil,
                upstreamPermissions: upstreamPermissions,
                connectionTarget: RemoteViewTabRecord(url: url).flatMap { record in record.cloudDesktop ? services.machines.cloudMachineConnectionTarget(machine: record.host) : nil }, loginKeychain: services.loginKeychain)
            page.onNavigate = { [weak self] target in
                pages.forget(key)
                self?.leaveAppPage(key, to: target)
            }
            // The toolbar's Quality menu runs the palette's Set Screen Sharing Quality… on this tab; where the
            // action does not run (Remote Hosts turned off by policy), the menu still sets the quality.
            page.onPickQuality = { [weak services, weak page] preset in
                let ran = services?.registry.perform("remote.setQuality", invocation: ActionInvocation(
                    target: ActionTargetRef(kind: .tab, id: key), arguments: ["quality": .string(preset.rawValue)], origin: .user)) ?? false
                if !ran { page?.selectQuality(preset) }
            }
            return page
        }
        if VaultPageAddress.matches(url) {
            let page = services.vaultPages.makePage(key: key, engine: engine, profile: profile)
            page.onNavigate = { [weak self] target in self?.leaveAppPage(key, to: target) }
            return page
        }
        if url?.isBookmarkPage == true {
            let page = services.bookmarkPages.makePage(key: key, engine: engine, profile: profile)
            page.onNavigate = { [weak self] target in self?.leaveAppPage(key, to: target) }
            page.webPage?.onOpenExternal = { [weak self] target in self?.leaveAppPage(key, to: target) }
            return page
        }
        let page = HistoryPageTab(id: BrowserTabID(rawValue: key), engine: engine, profile: profile,
                                  webPage: PageFactory(services: services).historyWebPage())
        page.onNavigate = { [weak self] target in self?.leaveAppPage(key, to: target) }
        page.webPage?.onOpenExternal = { [weak self] target in self?.leaveAppPage(key, to: target) }
        return page
    }

    /// The history page navigated to a web address: the tab becomes a real
    /// page of its record's engine (WebKit when Chromium cannot start).
    func leaveAppPage(_ key: String, to url: URL) {
        let profile = browserProfile?(key) ?? .default
        let config = BrowserTabConfiguration(id: BrowserTabID(rawValue: key), profile: profile, initialURL: url)
        guard let tab = tabModel(key), tab.browserEngine == BrowserEngineTag.cef.rawValue, browserTabs.cefUnavailable() == nil else {
            return swapPage(key, with: unproxiedWebKitPage(config))
        }
        // task-owner: one Chromium page creation; the tab swap is its only effect
        Task { [weak self] in
            guard let self else { return }
            let configured = await chromiumConfiguration(for: tab, base: config)
            if let page = try? await makeCEFTab(configured) {
                swapPage(key, with: page)
            } else {
                swapPage(key, with: unproxiedWebKitPage(config))
            }
        }
    }

    /// A WebKit page for `config`; a proxied tab's page stays blank (its URL is a remote
    /// machine's localhost, which WebKit would load from this Mac).
    private func unproxiedWebKitPage(_ config: BrowserTabConfiguration) -> WebKitTab {
        webKit.makeWebKitTab(id: config.id, profile: config.profile,
                             initialURL: pageRequests.staysOffThisMacLocalhost(config.id.rawValue) ? nil : config.initialURL)
    }
}
