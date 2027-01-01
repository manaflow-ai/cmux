import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextBrowserTabs
import CmuxNextCloud
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextFocus
import enum CmuxNextHomeEngine.AgentPaneHostKind
import CmuxNextMacScreen
import CmuxNextPages
import CmuxNextRemoteLocalhostService
import CmuxNextTabs
import Foundation

/// App adapters for ``CloudChatFocus`` and Cloud v2 machine tools (terminal, browser, New Tab picks, and browser badges).
typealias CloudChatFocus = CmuxNextCloud.CloudChatFocus

@MainActor
extension CmuxNextCloud.CloudChatFocus {
    /// ``LinkOpener/Make`` with what runs once the tab it opens is in the pane.
    typealias HeldMake = @MainActor (_ pane: PaneController, _ placed: (@MainActor (SurfaceID) -> Void)?, _ landed: (@MainActor () -> Void)?) -> Bool

    static func cloudChat(shownBy tab: TabModel?, byPerson: Bool = true, namesPlace: Bool = false, services: AppServices) -> AgentTabKey? {
        let shown = tab.map { tab -> CloudChatFocus.Shown in
            let m = services.machines.daemon(forTab: tab).machineID, tabs = services.agentTabs
            let v2 = tabs.cloudTerminals.chat(surface: tab.surface, browserMachine: tab.kind == .browser ? services.remoteLocalhost.boundMachine(ofTab: tab.id) : nil)
            return CloudChatFocus.Shown(machine: m, key: tab.id, fronts: v2, cloudMachine: nil, onCloud: tabs.views[tabs.tabKey(tab.id, machine: m)]?.offersCloudTools == true, isChat: tab.agentSession != nil)
        }
        return resolveTarget(CloudChatFocus.resolve(byPerson: byPerson, namesPlace: namesPlace, shown: shown))
    }

    static func cloudChat(showingPage page: String?, byPerson: Bool = true, namesPlace: Bool = false, services: AppServices) -> AgentTabKey? {
        guard let page, let origin = services.agentTabs.cloudPageOrigins[page], page.hasPrefix(LocalPageTab.prefix) || services.agentTabs.isNewTabPage(page) else { return nil }
        let shown = CloudChatFocus.Shown(machine: services.machines.local.machineID, key: page, fronts: origin.key.isEmpty ? nil : (origin.machine, origin.key), cloudMachine: origin.key.isEmpty ? origin.machine : nil, onCloud: false, isChat: false)
        return resolveTarget(CloudChatFocus.resolve(byPerson: byPerson, namesPlace: namesPlace, shown: shown))
    }

    private static func resolveTarget(_ r: CloudChatFocus) -> AgentTabKey? {
        switch r {
        case .asBefore: nil
        case .cloudChat(let m, let k): AgentTabKey(machine: m, key: k)
        case .cloudTab(let m): AgentTabKey(machine: m, key: "")
        }
    }

    /// The tab `pane` currently shows: a shown pane's strip selection is authoritative (even when nil for an app-only page).
    static func shownTab(of pane: PaneModel, services: AppServices) -> TabModel? {
        if let controller = services.paneController(for: pane) { return controller.selectedTab }
        return pane.tabs.indices.contains(pane.defaultTabIndex) ? pane.tabs[pane.defaultTabIndex] : nil
    }

    static func openOnCloud(_ kind: RightColumnPlacement.Kind, pane: PaneModel, invocation: ActionInvocation, namesPlace: Bool = false, cwd: String? = nil, typing: String? = nil, url: URL? = nil, split: SplitDirection? = nil, services: AppServices) -> Bool {
        let named = invocation.target?.kind == .tab ? pane.tabs.first { $0.id == invocation.target?.id } : nil
        let byPerson = invocation.origin == .user, placed = namesPlace || (invocation.besideCaller && !(kind == .browser && invocation.besideTakesFocus))
        let controller = services.paneController(for: pane), page = named == nil ? controller?.stripModel.selectedID?.rawValue : nil
        let shown = named ?? shownTab(of: pane, services: services)
        guard let target = cloudChat(shownBy: shown, byPerson: byPerson, namesPlace: placed, services: services) ?? cloudChat(showingPage: page, byPerson: byPerson, namesPlace: placed, services: services) else { return false }
        let child = shown.map { v2Chat(owning: $0, services: services) != nil } ?? false
        if child, services.agentTabs.cloudOpenToolOverride == nil, !offersCloudTools(target, services: services) { services.registry.refuse(WorkspaceVerbStrings.cloudChatClosed); return true }
        let place = CloudToolPlace.resolve(fromChat: !child, splitDown: split.map { $0 == .down })
        return openOnCloud(kind, chat: target, in: controller, cwd: cwd, typing: typing, url: url, split: split, byPerson: invocation.isPersonsOwnRun, place: place, services: services)
    }

    /// The Cloud v2 chat whose Terminal or Browser opened `tab` (``CloudTerminalMarks``); nil for the chat itself and
    /// for any other tab.
    static func v2Chat(owning tab: TabModel, services: AppServices) -> CloudTerminalMarks.Chat? {
        services.agentTabs.cloudTerminals.chat(surface: tab.surface, browserMachine: tab.kind == .browser ? services.remoteLocalhost.boundMachine(ofTab: tab.id) : nil)
    }

    /// Makes a Cloud v2 chat's machine terminal in the place its ask kept (``CloudToolPlaces``): the pane of the machine
    /// tab or New Tab page it was asked from, or a split of it.
    static func placeHeldTerminal(ofChat key: String, services: AppServices, make: @escaping HeldMake) -> Bool {
        guard let held = services.agentTabs.cloudToolPlaces.take(chat: key, browser: false) else { return false }
        return placeBrowser(in: held.pane, besideChat: false, split: held.place.splitsDown.map { $0 ? SplitDirection.down : SplitDirection.right }, focusing: .content, services: services) { target, placed in
            make(target, placed, held.landed)
        }
    }

    /// Whether chat tab `chat` is a Cloud v2 chat whose page can open its machine's terminal and browser now.
    static func offersCloudTools(_ chat: AgentTabKey, services: AppServices) -> Bool {
        services.agentTabs.views[services.agentTabs.tabKey(chat.key, machine: chat.machine)]?.offersCloudTools == true
    }

    /// Opens `kind` on `chat`'s Cloud v2 machine; returns false when the caller should keep the pane's own local route.
    static func openOnCloud(_ kind: RightColumnPlacement.Kind, chat: AgentTabKey, in source: PaneController? = nil, cwd: String? = nil, typing: String? = nil, url: URL? = nil, split: SplitDirection? = nil, byPerson: Bool = true, place: CloudToolPlace = .besideChat, onOpened: (@MainActor () -> Void)? = nil, services: AppServices) -> Bool {
        if kind == .browser, !CloudChatFocus.routesBrowserScheme(url?.scheme) { return false }
        if let override = services.agentTabs.cloudOpenToolOverride { return override(kind == .browser, chat, cwd, url) }
        guard kind == .terminal || kind == .browser, offersCloudTools(chat, services: services) else { return false }
        let places = services.agentTabs.cloudToolPlaces, kept = byPerson && place != .besideChat && source != nil, tab = services.agentTabs.tabKey(chat.key, machine: chat.machine)
        if kept, let source { places.expect(place, in: source, chat: tab.key, browser: kind == .browser, landed: onOpened) } else { places.forget(chat: tab.key, browser: kind == .browser) }
        let requestID = (source?.daemon.store ?? services.agentTabs.record(for: tab)?.store).flatMap {
            services.agentTabs.headerRequests.expect(chat: tab.key, store: $0, browser: kind == .browser, address: url?.absoluteString)
        }
        if let v2 = services.agentTabs.views[tab]?.openCloudTool(browser: kind == .browser, url: url, typing: kind == .terminal && typing?.hasSuffix("\n") == true ? typing : nil, byPerson: byPerson, requestID: requestID) {
            if v2, !kept { onOpened?() }
            return v2
        }
        places.forget(chat: tab.key, browser: kind == .browser)
        return false
    }

    /// Where chat tab `chat`'s header Files opens: this Mac's tree for a chat here; for an SSH chat, its
    /// machine's tree, read through that machine's daemon (never this Mac's folder).
    static func filesPlace(_ chat: AgentTabKey, services: AppServices) -> (link: AgentPaneGitLink, machine: DaemonService?, beside: String)? {
        guard let link = services.agentTabs.gitLinkScoped?(chat),
              let (tab, _) = chat.machine.isEmpty ? services.locateTab(chat.key) : services.locateTab(chat.key, onMachine: chat.machine) else { return nil }
        if link === services.agentGit.local {
            guard services.machines.daemon(forTab: tab).isLocal, let record = tab.agentSession, services.agentTabs.hostKind(record, listedHere: true) != .remote else { return nil }
            return (link, nil, chat.key)
        }
        guard let daemon = (try? services.machines.agentDaemon(forTab: tab)) ?? services.agentTabs.peerName(of: tab.id, machine: services.machines.daemon(forTab: tab).machineID).flatMap({ services.machines.peerDaemon(peer: $0) }) else { return nil }
        return (link, daemon, chat.key)
    }

    /// A cmux browser beside chat tab `chat` whose localhost is `machine`'s, reached through the proxy the Cloud v2
    /// bridge runs on this Mac (``RemoteLocalhostService/setProxyMachine(_:name:port:username:password:)``).
    static func openProxyBrowser(_ machine: AgentPaneOpenTabMachine, beside chat: AgentTabKey, url: URL?, requestID: UUID? = nil, services: AppServices) {
        guard let (_, pane) = chat.machine.isEmpty ? services.locateTab(chat.key) : services.locateTab(chat.key, onMachine: chat.machine),
              let source = services.paneController(for: pane) else { services.registry.refuse(WorkspaceVerbStrings.machineNotConnected); return }
        if let reason = services.cache.browserTabs.cefUnavailableReason() { services.registry.refuse(reason); return }
        let localhost = services.remoteLocalhost, id = RemoteLocalhostService.proxyMachinePrefix + machine.id
        guard localhost.setProxyMachine(id, name: machine.name, port: machine.port, username: machine.username, password: machine.password, everyHost: machine.everyHost) else {
            services.registry.refuse(WorkspaceVerbStrings.machineNotConnected); return
        }
        let header = services.agentTabs.headerRequests.take(requestID, chat: chat.key, store: source.daemon.store, browser: true, address: url?.absoluteString)
        let held = services.agentTabs.cloudToolPlaces.take(chat: chat.key, browser: true)
        services.agentTabs.cloudTerminals.noteBrowser(machine: id, chat: (chat.machine, chat.key))
        let cef = BrowserEngineTag.cef.rawValue, focus: FocusState.Target = url == nil ? .addressBar : .content, profile = source.signInProfile()
        makeProxyBoundPage(machine: id, url: url, profile: profile.engine, services: services) { [weak source] page in
            guard let source else { return page.close() }
            var handed = false
            let opened = placeBrowser(in: held?.pane ?? source, besideChat: held == nil, split: held?.place.splitsDown.map { $0 ? SplitDirection.down : SplitDirection.right }, focusing: focus, services: services) { target, placed in
                handed = true; localhost.expectPage(page, machine: id)
                let made = target.newBrowserTab(url: url, engine: cef, adopting: page, background: placed != nil, profile: profile.wire, placementOwner: placed != nil) { header?.created($0, in: target.daemon.store); placed?($0); held?.landed?() }
                if !made { page.close() }; return made
            }
            if !opened, !handed { page.close() }
        }
    }

    private static func makeProxyBoundPage(machine id: String, url: URL?, profile: BrowserProfileID, services: AppServices, then: @escaping @MainActor (any BrowserTab) -> Void) {
        let localhost = services.remoteLocalhost, cache = services.cache
        // task-owner: one proxy-bound CEF page built and handed to `then`; ends once handed over.
        Task {
            guard let config = await localhost.boundConfiguration(forProxyMachine: id, url: url, base: BrowserTabConfiguration(profile: profile, navigationGuard: .noLoopback)) else {
                services.registry.refuse(WorkspaceVerbStrings.machineNotConnected); return
            }
            do { then(try await cache.makeCEFTab(config)) } catch { services.registry.refuse(CloudStrings.errorText(error)) }
        }
    }

    static func openWebLinkIfCloud(_ url: URL, from source: PaneController?, background: Bool, revealing: Bool, adopting page: (any BrowserTab)?, prepare: (@MainActor () -> Bool)?, profile: String?, shownHere: (@MainActor (SurfaceID) -> Void)? = nil, services: AppServices?) -> Bool {
        guard page == nil, prepare == nil, profile == nil, shownHere == nil, let source, let services, let cloud = cloudChat(shownBy: source.selectedTab, services: services), CloudChatFocus.routesBrowserScheme(url.scheme) else { return false }
        if let v2 = services.agentTabs.views[services.agentTabs.tabKey(cloud.key, machine: cloud.machine)]?.openCloudTool(browser: true, url: url) { return v2 }
        return false
    }

    static func handleBoundIntent(_ intent: BrowserTabIntent, openerKey: String, page: any BrowserTab, services: AppServices, place: @escaping @MainActor (URL, BrowserNewTabDisposition, any BrowserTab) -> Void) -> Bool {
        guard let bound = services.remoteLocalhost.boundMachine(ofTab: openerKey) else { return false }
        if case .adoptTab(let child, _) = intent { services.remoteLocalhost.expectPage(child, machine: bound); return false }
        guard case .openURL(let url, let disposition) = intent, CloudChatFocus.routesBrowserScheme(url.scheme) else { return false }
        // A tab of a Cloud v2 machine's browser opens its links in tabs of that same machine.
        if services.remoteLocalhost.isProxyMachine(bound) {
            makeProxyBoundPage(machine: bound, url: url, profile: page.profileID, services: services) { child in services.remoteLocalhost.expectPage(child, machine: bound); place(url, disposition, child) }
            return true
        }
        return false
    }

    static func inheritBoundTab(child: SurfaceID, openerTabID: String, services: AppServices) {
        if let childKey = services.locateTab(surface: child)?.id, services.remoteLocalhost.inheritBinding(from: openerTabID, to: childKey) { services.cache.pageInstalls.bump([childKey], installed: false) }
    }

    /// Makes a Cloud tab (a browser, or a Cloud v2 chat's machine terminal) beside the chat `source` shows, as a tab of
    /// `source`, or in a new split of it.
    static func placeBrowser(in source: PaneController, besideChat: Bool, split: SplitDirection?, focusing: FocusState.Target, services: AppServices, make: @escaping LinkOpener.Make) -> Bool {
        if besideChat { return services.linkOpener.open(from: source, besideChat: true, kind: .browser, opening: .tool, focusing: focusing, make) }
        guard let split else { return make(source, nil) }
        return services.linkOpener.openInSplit(of: source, edge: split == .right ? .right : .bottom, focusing: focusing, make)
    }

    static func applyBrowserBadge(for tab: TabModel, daemon: DaemonService, workspace: String?, engine: BrowserEngineKind, to item: inout TabItem, services: AppServices) {
        let resolved = services.cache.existingBrowser(tab.id)?.tab.engineKind ?? engine
        switch services.remoteLocalhost.tabStripBadge(for: tab, url: tab.url.flatMap(URL.init(string:)), engine: resolved, known: (daemon as any RemoteLocalhostDaemon, workspace), isCloudMachine: { _ in false }) {
        case .cloud(let id, let help): item.setCloudChatBadge(name: services.machines.machineName(id)); item.machineBadgeHelp = help
        case .text(let text, let help): item.setBrowserMachineBadge(text, help: help, name: services.machines.tabColorName(daemon.machineID, badge: text), thisMac: RemoteLocalhostService.badgeIsThisMac(text))
        case .none: (item.machineBadge, item.machineBadgeHelp, item.machineName) = (nil, nil, services.machines.tabColorName(daemon.machineID, badge: nil))
        }
    }

    static func browserOmnibarBadge(key: String, url: URL?, services: AppServices) -> (text: String, help: String)? {
        let fallback = services.daemon(ofBrowserTab: key)
        if let badge = services.remoteLocalhost.omnibarBadge(for: key, url: url, engine: services.cache.existingBrowser(key)?.tab.engineKind, fallbackMachineID: fallback?.machineID, isCloudMachine: { _ in false }) { return badge }
        guard !MachineBrowserRecord.matches(url), !(services.cache.existingBrowser(key)?.tab is MachineBrowserPageTab), let d = fallback, !d.isLocal else { return nil }
        return (MachineBrowserStrings.thisMac, RemoteStrings.browserRunsOnThisMac(services.machines.machineName(d.machineID) ?? d.machineID))
    }
}

extension NewTabPage {
    static func opensOnCloud(_ request: AgentPaneOpenTab, chat: AgentTabKey, in pane: PaneController? = nil, services: AppServices, close: @escaping @MainActor () -> Void) -> Bool {
        guard MacScreenPages.pairingLinkRefusal(for: request.text) == nil, let pick = CloudChatFocus.pick(terminal: request.kind == .terminal, browser: request.kind == .browser, text: request.text, run: request.run, keep: request.keep, picked: request.picked) else { return false }
        let chatTab = services.agentTabs.tabKey(chat.key, machine: chat.machine).key
        let place = CloudToolPlace.resolve(fromChat: pane?.pane.tabs.contains { $0.id == chatTab || $0.id == chat.key } ?? true, splitDown: nil)
        switch pick {
        case .terminal(let typing): return CloudChatFocus.openOnCloud(.terminal, chat: chat, in: pane, typing: typing, place: place, onOpened: close, services: services)
        case .browser: return CloudChatFocus.openOnCloud(.browser, chat: chat, in: pane, url: request.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : browserURL(request, services: services), place: place, onOpened: close, services: services)
        }
    }

    static func recordCloudOrigin(_ key: String, cloud: AgentTabKey?, services: AppServices) {
        let openNative = Set(services.pages.keys(of: .nativeNewTab))
        services.agentTabs.cloudPageOrigins = services.agentTabs.cloudPageOrigins.filter { openNative.contains($0.key) || services.agentTabs.isNewTabPage($0.key) }
        services.agentTabs.cloudPageOrigins[key] = cloud
    }

    static func submitNativeOnCloud(_ key: String, text: String, kind: AgentPaneTabKind, search: Bool, cwd: String?, in pane: PaneController) -> Bool {
        guard let cloud = pane.services.agentTabs.cloudPageOrigins[key], let req = NewTabSubmit.nativeRequest(text: text.trimmingCharacters(in: .whitespacesAndNewlines), kind: kind, search: search, cwd: cwd, resolver: pane.services.cache.suggestionEngine.resolver),
              opensOnCloud(req, chat: cloud, in: pane, services: pane.services, close: closingPage(key, in: pane)) else { return false }
        pane.services.agentTabs.cloudPageOrigins[key] = nil
        return true
    }
}
