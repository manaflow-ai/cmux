import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextBrowser
import CmuxNextCloud
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextRemoteLocalhostService
import CmuxNextTabs
import Foundation

/// A person's new terminal or browser from a pane showing a Cloud tab (a Cloud chat shown in place, a Cloud machine's
/// remote terminal, a Cloud-bound browser, cmux#57249): the Cloud machine it runs on, decided before its place.
///
/// Its place is this Mac's own rule, the one a local chat or terminal takes (Ctrl-` and Shift-Cmd-L: a tab in the
/// pane, the chat dock's right column, `layout.newPanePlacement`; Cmd-D: the split plan of `PaneHandlers.split`).
/// Only the tab is made on the machine: a remote-terminal tab, or a browser tab whose localhost is the machine's.
/// Before, these keys took the chat header's Terminal and Browser route (a split carved beside the chat, on whichever
/// side its right column read), and Cmd-D on a Cloud terminal made a tab in its pane, then moved it to a split.
struct CloudTool {
    /// The Cloud chat the pane shows (machine and tab), or with an empty key a Cloud tab of `chat.machine` that is not a chat.
    let chat: AgentTabKey
    /// The folder the terminal starts in on the machine (the explicit one, else the chat's), nil for the machine's own.
    let folder: String?
    /// The open is the person's own key, click or menu choice (``ActionInvocation/isPersonsOwnRun``): a Cloud v2 chat's
    /// page spends it as the gesture its `tab.open` needs.
    var byPerson = true
    /// The open came from a machine terminal or machine browser a Cloud v2 chat opened (``CloudTerminalMarks``), not from
    /// the chat's own tab: its new terminal or browser lands in that pane or a split of it (``CloudToolPlace``), where the
    /// chat's own lands beside the chat.
    var fromMachineTab = false

    /// The Cloud tool of a person's `kind` open from `pane` (its named tab, else the one it shows, else the page it shows,
    /// as ``CloudFrontedChats/cloudChat(_:pane:invocation:namesPlace:services:)`` resolves it);
    /// nil for an open that stays on this Mac: a script's, one naming its own place, a browser on a local or internal address.
    @MainActor static func of(_ kind: RightColumnPlacement.Kind, pane: PaneModel, invocation: ActionInvocation, namesPlace: Bool = false,
                              cwd: String? = nil, url: URL? = nil, services: AppServices) -> CloudTool? {
        if kind == .browser, !CloudChatFocus.routesBrowserScheme(url?.scheme) { return nil }
        guard let chat = CloudFrontedChats.cloudChat(kind, pane: pane, invocation: invocation, namesPlace: namesPlace, services: services) else { return nil }
        let folder = cwd ?? (chat.key.isEmpty ? nil : services.agentTabs.terminalFolder(of: chat.key, machine: chat.machine, on: services.machines.session(chat.machine)?.daemon))
        let named = invocation.target?.kind == .tab ? pane.tabs.first { $0.id == invocation.target?.id } : nil
        let child = (named ?? CloudFrontedChats.shownTab(of: pane, services: services)).map { CloudFrontedChats.v2Chat(owning: $0, services: services) != nil } ?? false
        return CloudTool(chat: chat, folder: folder, byPerson: invocation.isPersonsOwnRun, fromMachineTab: child)
    }

    /// Makes the terminal on the machine as a tab of `pane`, or with `split` as the one tab of a new pane on that side of
    /// it (one daemon commit, `remote-terminal-tab-split-v1`; `before`: left or top). Unless `keepFocus` it takes the focus
    /// once made, as a local terminal does. `placed` runs with the tab once made (a slot, or with `placementOwner` a move
    /// into place that focuses it there, so it is not selected in `pane` first); `committing`
    /// as ``RemoteTerminalService/openTerminal(on:in:home:cwd:splitting:before:name:command:ratio:keepFocus:typing:placed:placementOwner:committing:finished:)``
    /// takes it; `finished` with it, or nil on a failure. True once handled: a refusal (the machine is not connected) says why.
    @MainActor @discardableResult
    func openTerminal(in pane: PaneModel, split: SplitDirection? = nil, before: Bool = false, typing: String? = nil, keepFocus: Bool = false,
                      placed: (@MainActor (SurfaceID) -> Void)? = nil, placementOwner: Bool = false,
                      committing: (@MainActor () -> (@MainActor (Bool) -> Void))? = nil,
                      finished: (@MainActor (SurfaceID?) -> Void)? = nil, services: AppServices) -> Bool {
        if let v2 = openOnV2Page(browser: false, url: nil, in: pane, split: split, services: services) { return v2 }
        if let override = services.agentTabs.frontedChats.placedToolOverride {
            return override(false, chat, pane.id, split.map { Self.side($0, before: before) })
        }
        guard let session = services.machines.session(chat.machine) else {
            services.registry.refuse(WorkspaceVerbStrings.machineNotConnected)
            return true
        }
        if let failure = services.remoteTerminals.openTerminal(on: session.daemon, in: pane, home: services.daemon(for: pane), cwd: folder,
                                                               splitting: split, before: before, keepFocus: keepFocus, typing: typing,
                                                               placed: placed, placementOwner: placementOwner, committing: committing, finished: finished) {
            services.registry.refuse(failure: failure)
        }
        return true
    }

    /// Makes the browser for the machine in `pane`, where `place` puts it: `place` runs once its page is made with an
    /// `adopt` that opens a tab adopting that page in a pane (a page bound to the machine's localhost, or on a machine
    /// whose localhost is not reachable, this Mac's page with the notice saying so). `source` is the pane the open came
    /// from (its sign-in profile); `split` the side of `pane` `place` splits, if it does. True once handled.
    @MainActor @discardableResult
    func openBrowser(url: URL?, in pane: PaneModel, from source: PaneController?, split: SplitDirection? = nil, services: AppServices,
                     place: @escaping @MainActor (_ adopt: @escaping CloudTool.Adopt) -> Bool) -> Bool {
        if let v2 = openOnV2Page(browser: true, url: url, in: pane, split: split, services: services) { return v2 }
        if let override = services.agentTabs.frontedChats.placedToolOverride { return override(true, chat, pane.id, split.map { Self.side($0, before: false) }) }
        guard let source, let session = services.machines.session(chat.machine) else {
            services.registry.refuse(WorkspaceVerbStrings.machineNotConnected)
            return true
        }
        return CloudFrontedChats.makeBrowser(machine: session.daemon, url: url, from: source, services: services, place: place)
    }

    /// A Cloud v2 chat's tool: its page opens the machine's, as its header does (``AgentPaneView/openCloudTool(browser:url:byPerson:event:)``,
    /// #75108); its machine has no session of this Mac to make a remote-terminal tab on. Nil for any other chat. From a
    /// machine terminal or machine browser the chat opened, the page's `tab.open` lands in `pane`, or with `split` in a
    /// split of it (``CloudToolPlaces``; Split Left and Up land right and down); from the chat itself, beside the chat.
    /// A machine tab whose chat is closed opens nothing and says so, never this Mac's shell.
    @MainActor private func openOnV2Page(browser: Bool, url: URL?, in pane: PaneModel, split: SplitDirection?, services: AppServices) -> Bool? {
        let tabs = services.agentTabs, tab = tabs.tabKey(chat.key, machine: chat.machine), places = tabs.cloudToolPlaces
        guard CloudFrontedChats.offersCloudTools(chat, services: services) else {
            guard fromMachineTab, tabs.frontedChats.placedToolOverride == nil else { return nil }
            services.registry.refuse(WorkspaceVerbStrings.cloudChatClosed)
            return true
        }
        let place = CloudToolPlace.resolve(fromChat: !fromMachineTab, splitDown: split.map { $0 == .down })
        if byPerson, place != .besideChat, let controller = services.paneController(for: pane) {
            places.expect(place, in: controller, chat: tab.key, browser: browser)
        } else {
            places.forget(chat: tab.key, browser: browser)
        }
        let opened = tabs.views[tab]?.openCloudTool(browser: browser, url: url, byPerson: byPerson)
        if opened != true { places.forget(chat: tab.key, browser: browser) }
        return opened
    }

    /// Opens a browser tab in `target` adopting the tool's page: `background`, `placementOwner` and `then` as
    /// ``PaneController/newBrowserTab(url:engine:background:placementOwner:then:)`` takes them; `onOpened` once made.
    typealias Adopt = @MainActor (_ target: PaneController, _ background: Bool, _ placementOwner: Bool,
                                  _ then: (@MainActor (SurfaceID) -> Void)?, _ onOpened: (@MainActor () -> Void)?) -> Bool

    /// Which machine a split's or tab's terminal runs on: as the pane it opens from says (``of(_:pane:invocation:namesPlace:cwd:url:services:)``),
    /// or as its caller already decided from the pane the person was in (Ctrl-` routed to a split by `layout.newPanePlacement`
    /// aims at another pane, whose own tab does not say).
    enum Decided {
        case fromPane
        case decided(CloudTool?)

        @MainActor func tool(_ kind: RightColumnPlacement.Kind, pane: PaneModel, invocation: ActionInvocation, namesPlace: Bool,
                             cwd: String?, services: AppServices) -> CloudTool? {
            switch self {
            case .fromPane: CloudTool.of(kind, pane: pane, invocation: invocation, namesPlace: namesPlace, cwd: cwd, services: services)
            case .decided(let tool): tool
            }
        }
    }

    /// The daemon's name of a split's side.
    nonisolated static func side(_ direction: SplitDirection, before: Bool) -> String {
        ConversationTabSplit(direction: direction, paneID: "", splitID: nil, before: before).wireDirection
    }
}

extension CloudFrontedChats {
    /// The Cloud chat or Cloud tab a person's `kind` open from `pane` acts for (``CloudChatFocus``), nil to open as before.
    @MainActor static func cloudChat(_ kind: RightColumnPlacement.Kind, pane: PaneModel, invocation: ActionInvocation, namesPlace: Bool,
                                     services: AppServices) -> AgentTabKey? {
        let named = invocation.target?.kind == .tab ? pane.tabs.first { $0.id == invocation.target?.id } : nil
        let byPerson = invocation.origin == .user, placed = namesPlace || (invocation.besideCaller && !(kind == .browser && invocation.besideTakesFocus))
        let page = named == nil ? services.paneController(for: pane)?.stripModel.selectedID?.rawValue : nil
        return cloudChat(shownBy: named ?? shownTab(of: pane, services: services), byPerson: byPerson, namesPlace: placed, services: services)
            ?? cloudChat(showingPage: page, byPerson: byPerson, namesPlace: placed, services: services)
    }

    /// A page bound to `machine`'s localhost (``makeBoundPage``), handed to `place`'s `adopt`; a page `place` does not
    /// adopt is closed. A machine whose localhost does not reach this Mac gets this Mac's page with a notice saying so.
    @MainActor static func makeBrowser(machine: DaemonService, url: URL?, from source: PaneController, services: AppServices,
                                       place: @escaping @MainActor (_ adopt: @escaping CloudTool.Adopt) -> Bool) -> Bool {
        if let reason = services.cache.browserTabs.cefUnavailableReason() { services.registry.refuse(reason); return true }
        let cef = BrowserEngineTag.cef.rawValue, route = services.remoteLocalhost.route(daemon: machine, workspace: nil, engine: .cef)
        guard case .machine = route else {
            let notice = RemoteStrings.browserRunsOnThisMac(services.remoteTerminals.sessionName(of: machine), route: route)
            _ = place { target, background, owner, then, onOpened in
                target.newBrowserTab(url: url, engine: cef, background: background, notice: notice, placementOwner: owner) { then?($0); onOpened?() }
            }
            return true
        }
        let profile = source.signInProfile(), localhost = services.remoteLocalhost, id = machine.machineID
        makeBoundPage(for: machine, url: url, profile: profile.engine, services: services) { page in
            var handed = false
            let opened = place { target, background, owner, then, onOpened in
                handed = true; localhost.expectPage(page, machine: id)
                let made = target.newBrowserTab(url: url, engine: cef, adopting: page, background: background, profile: profile.wire, placementOwner: owner) { then?($0); onOpened?() }
                if !made { page.close() }; return made
            }
            if !opened, !handed { page.close() }
        }
        return true
    }
}
