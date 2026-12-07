import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextBrowser
import CmuxNextCloud
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextRemoteLocalhostService
import CmuxNextTabs
import Foundation

/// A person's new terminal or browser from a pane showing a Cloud tab (cmux#57249): the Cloud machine it runs on, decided
/// before its place. The place is this Mac's own rule (Ctrl-`, Shift-Cmd-L: a tab, the dock's right column,
/// `layout.newPanePlacement`; Cmd-D: `PaneHandlers.split`'s plan); only the tab is made on the machine. Before, these keys
/// took the chat header's beside-the-chat split, and Cmd-D on a Cloud terminal made a tab in its pane, then moved it.
struct CloudTool {
    /// The Cloud chat the pane shows (machine and tab), or with an empty key a Cloud tab of `chat.machine` that is not a chat.
    let chat: AgentTabKey
    /// The folder the terminal starts in on the machine (the explicit one, else the chat's), nil for the machine's own.
    let folder: String?
    /// The person's own key, click or menu choice (``ActionInvocation/isPersonsOwnRun``): a v2 chat's `tab.open` gesture.
    var byPerson = true
    /// The pane the open came from, and whether it shows a machine tab a Cloud v2 chat opened (``CloudToolPlace``).
    var origin: PaneModel? = nil
    var fromV2Tool = false

    /// The Cloud tool of a person's `kind` open from `pane` (``CloudFrontedChats/cloudChat(_:pane:invocation:namesPlace:services:)``);
    /// nil for an open that stays on this Mac: a script's, one naming its own place, a browser on a local or internal address.
    @MainActor static func of(_ kind: RightColumnPlacement.Kind, pane: PaneModel, invocation: ActionInvocation, namesPlace: Bool = false,
                              cwd: String? = nil, url: URL? = nil, services: AppServices) -> CloudTool? {
        if kind == .browser, !CloudChatFocus.routesBrowserScheme(url?.scheme) { return nil }
        guard let chat = CloudFrontedChats.cloudChat(kind, pane: pane, invocation: invocation, namesPlace: namesPlace, services: services) else { return nil }
        let folder = cwd ?? (chat.key.isEmpty ? nil : services.agentTabs.terminalFolder(of: chat.key, machine: chat.machine, on: services.machines.session(chat.machine)?.daemon))
        let named = invocation.target?.kind == .tab ? pane.tabs.first { $0.id == invocation.target?.id } : nil
        let shown = named ?? CloudFrontedChats.shownTab(of: pane, services: services)
        let fromV2Tool = shown.map { CloudFrontedChats.v2Chat(owning: $0, services: services) != nil } ?? false
        return CloudTool(chat: chat, folder: folder, byPerson: invocation.isPersonsOwnRun, origin: pane, fromV2Tool: fromV2Tool)
    }

    /// Makes the terminal on the machine as a tab of `pane`, or with `split` as the one tab of a new pane on that side
    /// (one daemon commit, `remote-terminal-tab-split-v1`; `before`: left or top), focused unless `keepFocus`. `placed`,
    /// `placementOwner`, `committing` and `finished` as ``RemoteTerminalService`` takes them. True once handled.
    @MainActor @discardableResult
    func openTerminal(in pane: PaneModel, split: SplitDirection? = nil, before: Bool = false, typing: String? = nil, keepFocus: Bool = false,
                      placed: (@MainActor (SurfaceID) -> Void)? = nil, placementOwner: Bool = false,
                      committing: (@MainActor () -> (@MainActor (Bool) -> Void))? = nil,
                      finished: (@MainActor (SurfaceID?) -> Void)? = nil, services: AppServices) -> Bool {
        if let v2 = openOnV2Page(.terminal, typing: typing, split: split, services: services) { return v2 }
        if let override = services.agentTabs.frontedChats.placedToolOverride {
            return override(false, chat, pane.id, split.map { Self.side($0, before: before) })
        }
        guard let session = services.machines.session(chat.machine) else { services.registry.refuse(WorkspaceVerbStrings.machineNotConnected); return true }
        if let failure = services.remoteTerminals.openTerminal(on: session.daemon, in: pane, home: services.daemon(for: pane), cwd: folder,
                                                               splitting: split, before: before, keepFocus: keepFocus, typing: typing,
                                                               placed: placed, placementOwner: placementOwner, committing: committing, finished: finished) {
            services.registry.refuse(failure: failure)
        }
        return true
    }

    /// Makes the machine's browser where `place` puts it, once its page is made (``CloudFrontedChats/makeBrowser``); `source`
    /// gives the sign-in profile, `split` the side of `pane` `place` splits, if it does. True once handled.
    @MainActor @discardableResult
    func openBrowser(url: URL?, in pane: PaneModel, from source: PaneController?, split: SplitDirection? = nil, services: AppServices,
                     place: @escaping @MainActor (_ adopt: @escaping CloudTool.Adopt) -> Bool) -> Bool {
        if let v2 = openOnV2Page(.browser, url: url, split: split, services: services) { return v2 }
        if let override = services.agentTabs.frontedChats.placedToolOverride { return override(true, chat, pane.id, split.map { Self.side($0, before: false) }) }
        guard let source, let session = services.machines.session(chat.machine) else { services.registry.refuse(WorkspaceVerbStrings.machineNotConnected); return true }
        return CloudFrontedChats.makeBrowser(machine: session.daemon, url: url, from: source, services: services, place: place)
    }

    /// A Cloud v2 chat's tool, opened by its page (#75108): beside the chat from the chat, else in the machine tab's pane or
    /// a `split` of it (``CloudToolPlace``, #75394); a closed chat's machine tab opens nothing and says so. Nil otherwise.
    @MainActor private func openOnV2Page(_ kind: RightColumnPlacement.Kind, url: URL? = nil, typing: String? = nil, split: SplitDirection?,
                                         services: AppServices) -> Bool? {
        let offers = CloudFrontedChats.offersCloudTools(chat, services: services)
        let overrides = services.agentTabs.frontedChats
        if fromV2Tool, !offers, overrides.openToolOverride == nil, overrides.placedToolOverride == nil { services.registry.refuse(WorkspaceVerbStrings.cloudChatClosed); return true }
        guard offers else { return nil }
        let place = CloudToolPlace.resolve(fromChat: !fromV2Tool, splitDown: split.map { $0 == .down })
        return CloudFrontedChats.openOnCloud(kind, chat: chat, in: origin.flatMap { services.paneController(for: $0) }, cwd: folder, typing: typing,
                                             url: url, split: split, byPerson: byPerson, place: place, services: services)
    }

    /// Opens a browser tab in `target` adopting the tool's page (as ``PaneController/newBrowserTab``); `onOpened` once made.
    typealias Adopt = @MainActor (_ target: PaneController, _ background: Bool, _ placementOwner: Bool,
                                  _ then: (@MainActor (SurfaceID) -> Void)?, _ onOpened: (@MainActor () -> Void)?) -> Bool

    /// Which machine a split's or tab's terminal runs on: as its pane says, or as its caller decided from the pane the
    /// person was in (Ctrl-` routed by `layout.newPanePlacement` aims at another pane, whose own tab does not say).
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

    /// A page bound to `machine`'s localhost (``makeBoundPage``), else this Mac's with a notice, handed to `place`'s `adopt`.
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
