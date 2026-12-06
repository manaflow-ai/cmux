import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextBrowserTabs
import CmuxNextCloud
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextFocus
import CmuxNextMacScreen
import CmuxNextPages
import CmuxNextRemoteLocalhostService
import CmuxNextTabs
import Foundation

/// App adapters for ``CloudChatFocus`` (cmux#57249).
extension CloudFrontedChats {
    static func cloudChat(shownBy tab: TabModel?, byPerson: Bool = true, namesPlace: Bool = false, services: AppServices) -> AgentTabKey? {
        let shown = tab.map { tab -> CloudChatFocus.Shown in
            let m = services.machines.daemon(forTab: tab).machineID, tabs = services.agentTabs, front = tabs.frontedChats.front(of: AgentTabKey(machine: m, key: tab.id)), v2 = tabs.cloudTerminals.chat(surface: tab.surface, browserMachine: tab.kind == .browser ? services.remoteLocalhost.boundMachine(ofTab: tab.id) : nil) // v2: a Cloud v2 chat's machine terminal or browser
            return CloudChatFocus.Shown(machine: m, key: tab.id, fronts: front.map { (machine: $0.machine, key: $0.key) } ?? v2, cloudMachine: tabCloudMachine(tab, services: services), onCloud: services.machines.session(m) != nil || tabs.views[tabs.tabKey(tab.id, machine: m)]?.offersCloudTools == true, isChat: tab.agentSession != nil)
        }
        return resolveTarget(CloudChatFocus.resolve(byPerson: byPerson, namesPlace: namesPlace, shown: shown))
    }
    private static func tabCloudMachine(_ tab: TabModel, services: AppServices) -> String? {
        if tab.kind == .remoteTerminal, let ref = tab.remote, let t = services.machines.daemon(session: ref.sessionID), services.machines.session(t.machineID) != nil { return t.machineID }
        return tab.kind == .browser ? services.remoteLocalhost.boundMachine(ofTab: tab.id).flatMap { services.machines.session($0) != nil ? $0 : nil } : nil
    }
    static func cloudChat(showingPage page: String?, byPerson: Bool = true, namesPlace: Bool = false, services: AppServices) -> AgentTabKey? {
        guard let page, let origin = services.agentTabs.frontedChats.pageOrigins[page], page.hasPrefix(LocalPageTab.prefix) || services.agentTabs.isNewTabPage(page) else { return nil }
        let shown = CloudChatFocus.Shown(machine: services.machines.local.machineID, key: page, fronts: origin.key.isEmpty ? nil : (origin.machine, origin.key), cloudMachine: origin.key.isEmpty ? origin.machine : nil, onCloud: false, isChat: false)
        return resolveTarget(CloudChatFocus.resolve(byPerson: byPerson, namesPlace: namesPlace, shown: shown))
    }
    /// Converts a resolved ``CloudChatFocus`` into an ``AgentTabKey``; an empty `key` denotes a non-chat Cloud tab
    /// (remote terminal or Cloud-bound browser) targeting `machine` directly.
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
        // From a machine terminal or machine browser a Cloud v2 chat opened: the new one lands in that tab's pane or
        // a split of it, as from a terminal of this Mac (CloudToolPlace). A chat that is closed opens nothing and says
        // so: its machine tab never drops back to this Mac's shell.
        let child = shown.map { v2Chat(owning: $0, services: services) != nil } ?? false
        if child, services.agentTabs.frontedChats.openToolOverride == nil, !offersCloudTools(target, services: services) { services.registry.refuse(WorkspaceVerbStrings.cloudChatClosed); return true }
        let place = CloudToolPlace.resolve(fromChat: !child, splitDown: split.map { $0 == .down })
        return openOnCloud(kind, chat: target, in: controller, cwd: cwd, typing: typing, url: url, split: split, byPerson: invocation.isPersonsOwnRun, place: place, services: services)
    }

    /// The Cloud v2 chat whose Terminal or Browser opened `tab` (``CloudTerminalMarks``); nil for the chat itself and
    /// for any other tab.
    static func v2Chat(owning tab: TabModel, services: AppServices) -> CloudTerminalMarks.Chat? {
        services.agentTabs.cloudTerminals.chat(surface: tab.surface, browserMachine: tab.kind == .browser ? services.remoteLocalhost.boundMachine(ofTab: tab.id) : nil)
    }

    /// Makes a Cloud v2 chat's machine terminal in the place its ask kept (``CloudToolPlaces``): the pane of the machine
    /// tab or New Tab page it was asked from, or a split of it. False when no place was kept (the chat's own Terminal),
    /// so the caller opens it beside the chat.
    ///
    /// `make` runs `landed` once the terminal's tab is in the pane, as the machine browser does. The place's own
    /// `landed` closes the New Tab page the pick came from: run when `make` returned (the daemon had not made the
    /// tab yet), it closed the only tab of a pane Cmd-D had just split off, and the terminal then landed in a pane
    /// with nothing drawn, 80 by 24 and out of focus's reach until the next split laid the workspace out again.
    static func placeHeldTerminal(ofChat key: String, services: AppServices, make: @escaping HeldMake) -> Bool {
        guard let held = services.agentTabs.cloudToolPlaces.take(chat: key, browser: false) else { return false }
        return placeBrowser(in: held.pane, besideChat: false, split: held.place.splitsDown.map { $0 ? SplitDirection.down : SplitDirection.right }, focusing: .content, services: services) { target, placed in
            make(target, placed, held.landed)
        }
    }
    /// ``LinkOpener/Make`` with what runs once the tab it opens is in the pane.
    typealias HeldMake = @MainActor (_ pane: PaneController, _ placed: (@MainActor (SurfaceID) -> Void)?, _ landed: (@MainActor () -> Void)?) -> Bool

    /// Whether chat tab `chat` is a Cloud v2 chat whose page can open its machine's terminal and browser now.
    static func offersCloudTools(_ chat: AgentTabKey, services: AppServices) -> Bool {
        services.agentTabs.views[services.agentTabs.tabKey(chat.key, machine: chat.machine)]?.offersCloudTools == true
    }

    /// Opens `kind` on `chat`'s Cloud machine; returns false when the caller should keep the pane's own local route.
    static func openOnCloud(_ kind: RightColumnPlacement.Kind, chat: AgentTabKey, in source: PaneController? = nil, cwd: String? = nil, typing: String? = nil, url: URL? = nil, split: SplitDirection? = nil, byPerson: Bool = true, place: CloudToolPlace = .besideChat, onOpened: (@MainActor () -> Void)? = nil, services: AppServices) -> Bool {
        if kind == .browser, !CloudChatFocus.routesBrowserScheme(url?.scheme) { return false }
        if kind == .terminal || kind == .browser, offersCloudTools(chat, services: services) { // a Cloud v2 chat: its page opens the machine's, as its header does
            // The page's `tab.open` lands at `place` of `source` (CloudToolPlaces); `onOpened` waits for it there.
            // Keyed by the chat's settled tab id, the one its page's `tab.open` is routed by.
            let places = services.agentTabs.cloudToolPlaces, kept = byPerson && place != .besideChat && source != nil, tab = services.agentTabs.tabKey(chat.key, machine: chat.machine)
            if kept, let source { places.expect(place, in: source, chat: tab.key, browser: kind == .browser, landed: onOpened) } else { places.forget(chat: tab.key, browser: kind == .browser) }
            if let v2 = services.agentTabs.views[tab]?.openCloudTool(browser: kind == .browser, url: url, typing: kind == .terminal && typing?.hasSuffix("\n") == true ? typing : nil, byPerson: byPerson) { if v2, !kept { onOpened?() }; return v2 }
            places.forget(chat: tab.key, browser: kind == .browser)
        }
        let folder = cwd ?? (chat.key.isEmpty ? nil : services.agentTabs.terminalFolder(of: chat.key, machine: chat.machine, on: services.machines.session(chat.machine)?.daemon))
        if let override = services.agentTabs.frontedChats.openToolOverride { let ok = override(kind == .browser, chat, folder, typing) ?? false; if ok { onOpened?() }; return ok }
        if !chat.key.isEmpty { return openTool(kind, chat: chat, cwd: folder, typing: typing, url: url, splitDown: split == .down, onOpened: onOpened, services: services) ?? false }
        guard let session = services.machines.session(chat.machine), let source else { return false }
        if kind == .browser { return openBrowser(machine: session.daemon, in: source, besideChat: false, split: split, url: url, onOpened: onOpened, services: services) }
        guard kind == .terminal else { return false }
        if let failure = services.remoteTerminals.openTerminal(on: session.daemon, in: source.pane, home: source.daemon, cwd: folder, splitting: split, typing: typing, finished: { if $0 != nil { onOpened?() } }) { services.registry.refuse(failure: failure) }
        return true
    }
    static func applyBrowserBadge(for tab: TabModel, daemon: DaemonService, workspace: String?, engine: BrowserEngineKind, to item: inout TabItem, services: AppServices) {
        let resolved = services.cache.existingBrowser(tab.id)?.tab.engineKind ?? engine
        switch services.remoteLocalhost.tabStripBadge(for: tab, url: tab.url.flatMap(URL.init(string:)), engine: resolved, known: (daemon, workspace), isCloudMachine: { services.machines.session($0) != nil }) {
        case .cloud(let id, let help): item.setCloudChatBadge(name: services.machines.machineName(id)); item.machineBadgeHelp = help
        case .text(let text, let help): (item.machineBadge, item.machineBadgeHelp, item.machineName) = (text, help, services.machines.tabColorName(daemon.machineID, badge: text))
        case .none: (item.machineBadge, item.machineBadgeHelp, item.machineName) = (nil, nil, services.machines.tabColorName(daemon.machineID, badge: nil))
        }
    }
    static func browserOmnibarBadge(key: String, url: URL?, services: AppServices) -> (text: String, help: String)? {
        let fallback = services.daemon(ofBrowserTab: key)
        if let badge = services.remoteLocalhost.omnibarBadge(for: key, url: url, engine: services.cache.existingBrowser(key)?.tab.engineKind, fallbackMachineID: fallback?.machineID, isCloudMachine: { services.machines.session($0) != nil }) { return badge }
        guard !MachineBrowserRecord.matches(url), !(services.cache.existingBrowser(key)?.tab is MachineBrowserPageTab), let d = fallback, !d.isLocal, services.machines.session(d.machineID) == nil else { return nil }
        return (MachineBrowserStrings.thisMac, RemoteStrings.browserRunsOnThisMac(services.machines.machineName(d.machineID) ?? d.machineID))
    }
}

extension NewTabPage {
    static func opensOnCloud(_ request: AgentPaneOpenTab, chat: AgentTabKey, in pane: PaneController? = nil, services: AppServices, close: @escaping @MainActor () -> Void) -> Bool {
        guard request.surface == nil, MacScreenPages.pairingLinkRefusal(for: request.text) == nil, let pick = CloudChatFocus.pick(terminal: request.kind == .terminal, browser: request.kind == .browser, text: request.text, run: request.run, keep: request.keep, picked: request.picked) else { return false }
        let chatTab = services.agentTabs.tabKey(chat.key, machine: chat.machine).key
        let place = CloudToolPlace.resolve(fromChat: pane?.pane.tabs.contains { $0.id == chatTab || $0.id == chat.key } ?? true, splitDown: nil)
        switch pick {
        // A Cloud v2 chat's pick lands in the page's own pane, then the page closes; a page in the chat's own pane (its
        // dock) opens beside the chat, as the header's buttons do (CloudToolPlace).
        case .terminal(let typing): return CloudFrontedChats.openOnCloud(.terminal, chat: chat, in: pane, typing: typing, place: place, onOpened: close, services: services)
        case .browser: return CloudFrontedChats.openOnCloud(.browser, chat: chat, in: pane, url: request.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : browserURL(request, services: services), place: place, onOpened: close, services: services)
        }
    }
    static func recordCloudOrigin(_ key: String, cloud: AgentTabKey?, services: AppServices) {
        let fronts = services.agentTabs.frontedChats, openNative = Set(services.pages.keys(of: .nativeNewTab))
        fronts.pageOrigins = fronts.pageOrigins.filter { openNative.contains($0.key) || services.agentTabs.isNewTabPage($0.key) }; fronts.pageOrigins[key] = cloud
    }
    static func submitNativeOnCloud(_ key: String, text: String, kind: AgentPaneTabKind, search: Bool, cwd: String?, in pane: PaneController) -> Bool {
        guard let cloud = pane.services.agentTabs.frontedChats.pageOrigins[key], let req = NewTabSubmit.nativeRequest(text: text.trimmingCharacters(in: .whitespacesAndNewlines), kind: kind, search: search, cwd: cwd, resolver: pane.services.cache.suggestionEngine.resolver),
              opensOnCloud(req, chat: cloud, in: pane, services: pane.services, close: closingPage(key, in: pane)) else { return false }
        pane.services.agentTabs.frontedChats.pageOrigins[key] = nil; return true
    }
}
