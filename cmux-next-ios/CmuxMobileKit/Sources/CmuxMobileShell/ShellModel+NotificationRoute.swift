#if os(iOS)
import CmuxMobileAgentChat
import CmuxMobileChief
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI

/// Where a tapped notification opens (verify/rich-push.md, "Tap routing"),
/// decided from what the phone knows now.
enum NotificationTarget: Equatable {
    /// The named Home conversation, if the route supplies one; nil opens the Mac Chief.
    case chief(conversationID: String?)
    /// The agent's chat.
    case chat(AgentChatDestination)
    /// A workspace at one of its tabs: a terminal, a browser tab, an agent tab.
    case workspace(id: String, tabID: String?)
    /// The Workspaces list (a cloud group link that names no workspace).
    case workspaces
    /// The Mac's tree has not arrived yet: try again when it does.
    case wait
    /// Nothing more exact is known: the Feed.
    case feed

    /// - `chat`: the chat a session or a tab is bound to, when known.
    /// - `workspace`: the workspace (with its Mac) that lists `tabID`, when known.
    /// - `phase`: the route's Mac's data phase.
    /// - `canLink`: whether the phone may dial the route's Mac at all.
    /// - `expired`: the route waited its whole budget (`NotificationRouter.waitBudget`).
    static func decide(_ route: NotificationRoute,
                       chat: (NotificationRoute) -> AgentChatDestination?,
                       workspace: (String) -> Workspace?,
                       phase: (String) -> MacDataMachine.Phase,
                       canLink: (String) -> Bool,
                       expired: Bool) -> NotificationTarget {
        if route.kind == "chief" { return .chief(conversationID: route.conversationID) }
        // A terminal notification opens its terminal, never a chat bound elsewhere.
        // A terminal agent's event (no acpmux session, its terminal's tab) opens its terminal too.
        let terminalTab = route.sessionID == nil && route.workspaceID.flatMap(workspace).map { ws in
            (route.mac == nil || ws.macID == route.mac)
                && ws.tabStubs.contains { $0.id == route.tabID && $0.kind == .terminal }
        } == true
        if route.kind != "terminal", !terminalTab, let destination = chat(route) {
            // The chat resolver already uses the source Mac. Its tree can arrive
            // ahead of the workspace cache, so accept a missing cache entry;
            // reject a cached entry that proves a different Mac owns this chat.
            if let sourceMac = route.mac, let owner = workspace(destination.workspaceID)?.macID {
                if owner == sourceMac { return .chat(destination) }
            } else {
                return .chat(destination)
            }
        }
        if let id = route.workspaceID, let ws = workspace(id), route.mac == nil || ws.macID == route.mac {
            let tab = route.tabID.flatMap { tab in ws.tabStubs.contains(where: { $0.id == tab }) ? tab : nil }
            if tab != nil || route.kind == "terminal" || route.tabID == nil { return .workspace(id: ws.id, tabID: tab) }
        }
        guard let mac = route.mac, !expired else { return .feed }
        // Wait only while the Mac's tree can still arrive (review #4).
        switch phase(mac) {
        case .live, .empty, .failed, .offline: return .feed
        case .cached(.offline), .cached(.failed): return .feed
        case .idle: return canLink(mac) ? .wait : .feed
        case .loading, .cached: return .wait
        }
    }
}

extension ShellModel {
    /// Opens a tapped notification on its Mac: Chief's reply on Home, an
    /// agent's event in its chat, a terminal (or browser) notification at its
    /// tab. Returns false while the Mac's tree has not arrived, so the shell
    /// tries again when it does.
    func openRoute(_ route: NotificationRoute) -> Bool {
        if route.kind == NotificationRoute.supportReplyKind {
            // The support chat lives under Settings > Contact Support (`support.chat` switch).
            guard DevSwitch.supportChatEnabled else { return true }
            cancelRestore()
            navigate([.tab(.settings), .settings([.supportChat])])
            return true
        }
        if let cloud = route.cloud {
            // No Cloud on the iPhone for now (CloudGate): a Cloud push opens nothing.
            guard CloudGate.enabled else { return true }
            cancelRestore()
            tab = .chief
            cloudChats = CloudChatsPresentation(attention: cloud)
            return true
        }
        // Signed in, but the live link is not attached yet (a cold launch while
        // the account settles): no Mac's tree can be read, so `decide` would
        // settle for the Feed. Wait instead; ShellView tries again once the link is
        // attached (and on each tree change), and the
        // route's budget still ends the wait.
        if route.mac != nil, live == nil, !mockMode, !reviewDemo, auth.isSignedIn, !NotificationRouter.shared.isExpired() {
            tab = routeFallbackTab
            return false
        }
        if let link = route.link { return openLink(link) } // ShellModel+Links.swift
        // The notification's Mac (one link per Mac): its link opens now if it
        // was idle, so the chat and its answers reach that Mac. Chief runs on
        // the Mac the person picked, so a Chief notification also picks that Mac.
        if let mac = route.mac, !mac.isEmpty, let live, live.canLink(macID: mac) {
            if route.kind == "chief", live.focusedMacID != mac || live.chiefHomeID != mac { live.select(macID: mac) } else { live.touch(mac) }
        }
        let target = NotificationTarget.decide(
            route,
            chat: { [live] in live?.destination(sessionID: $0.sessionID, workspaceID: $0.workspaceID, tabID: $0.tabID, macID: $0.mac) },
            workspace: { [store] in store.workspace(id: $0) },
            phase: { [store] in store.macDataPhase($0) },
            canLink: { [live] in live?.canLink(macID: $0) ?? false },
            expired: NotificationRouter.shared.isExpired()
        )
        switch target {
        case .wait:
            tab = routeFallbackTab
            return false
        case .feed:
            tab = routeFallbackTab
            toast = NotificationTarget.fallbackToast(route, macName: macName(route.mac), feedEnabled: feedEnabled)
        case .workspace(let id, _) where store.workspace(id: id) == nil:
            // Defensive only: `decide` read this same store a moment ago on the
            // main actor. Should it ever be gone, the Feed, never a wait.
            tab = routeFallbackTab
            toast = NotificationTarget.fallbackToast(route, macName: macName(route.mac), feedEnabled: feedEnabled)
        default:
            open(target: target)
        }
        return true
    }

    /// Shows a decided target: a named conversation on Home, a chat on the Feed, or a workspace.
    func open(target: NotificationTarget) {
        switch target {
        // Each opens through `navigate` (ShellModel+Navigation.swift): the tab, then its stack once
        // the tab is drawn and no push or pop runs.
        case .chief(let conversationID):
            // The notification's own conversation: the Mac Chief, the Cloud
            // Chief, or another conversation of the Mac's Home list.
            navigate([.tab(.chief), .chief(NavigationPath(chiefConversation: conversationID))])
        case .chat(let destination):
            if feedEnabled {
                navigate([.tab(.feed), .feed([destination])])
            } else {
                // The Feed is hidden: the chat opens on Home, which shows agent chats too.
                navigate([.tab(.chief), .chief(NavigationPath([destination]))])
            }
        case .workspace(let id, let tabID):
            guard let workspace = store.workspace(id: id) else { return }
            store.markSeen(workspace.id)
            showWorkspacePage(workspace, tabID: tabID)
        case .workspaces:
            navigate([.tab(.workspaces), .workspaces([], rebuild: false)])
        case .wait, .feed:
            tab = routeFallbackTab
        }
    }

    /// Shows `workspace`'s page on Workspaces, at `tabID` when one is named (a link, a tapped
    /// notification, a Feed item): Workspaces, then the page as ``placeWorkspacePage(_:tabID:)``
    /// decides in its turn, so a page a step before it put up (the launch restore's) counts.
    func showWorkspacePage(_ workspace: Workspace, tabID: String?) {
        navigate([.tab(.workspaces), .workspacePage(workspace, tabID: tabID)])
    }

    /// The `.workspacePage` step, as `WorkspacePageStep` decides from the pages in the stack now.
    /// Its page already up selects the tab in place: a second page of it would share its
    /// terminals' hosts and size claims, and the first one's teardown would end them.
    func placeWorkspacePage(_ workspace: Workspace, tabID: String?) {
        // Each page by the id the store resolves it to: a new workspace's page keeps its
        // placeholder's id once the Mac made it.
        let stack = workspacesPath.map { store.workspace(id: $0.id)?.id ?? $0.id }
        switch WorkspacePageStep.decide(stack: stack, opening: workspace.id) {
        case .inPlace(let keep):
            if workspacesPath.count > keep { workspacesPath.removeSubrange(keep...) }
            if let tabID { store.showInPlace(tabID: tabID, in: workspace.id) }
        case .push, .replace:
            if let tabID { store.requestOpen(tabID: tabID, in: workspace.id) }
            // In one change of the path; another workspace's page is built new (as `.workspaces`
            // with `rebuild`), so it never keeps the old one's tabs.
            if !workspacesPath.isEmpty { workspacePage &+= 1 }
            workspacesPath = [workspace]
        }
    }

    /// Where a tapped notification that names no screen still open lands, and where a route
    /// waits for its Mac: the Feed, or Home (the app's default screen) while it is hidden
    /// (``FeedGate``).
    var routeFallbackTab: RootTab { feedEnabled ? .feed : .chief }

    func macName(_ id: String?) -> String? {
        guard let id else { return nil }
        return store.teams.flatMap(\.macs).first { $0.id == id }?.name
    }
}

extension NotificationTarget {
    /// Said when a tap that named a chat, workspace or tab settles for the Feed
    /// (the screen is gone, its Mac is offline, or its tree never came): the
    /// person sees why the exact screen did not open. Nil when the Feed is what
    /// the notification points at. With the Feed hidden (``FeedGate``) the tap lands
    /// on Home and the toast never names the Feed.
    static func fallbackToast(_ route: NotificationRoute, macName: String?, feedEnabled: Bool = FeedGate.isEnabled()) -> CmuxMobileToast? {
        guard route.kind != "chief", route.sessionID != nil || route.workspaceID != nil || route.tabID != nil else { return nil }
        let mac = macName ?? String(localized: "your Mac")
        let text = feedEnabled ? String(localized: "Couldn't open that on \(mac). Showing the Feed.") : String(localized: "Couldn't open that on \(mac).")
        return CmuxMobileToast(symbol: ToastSymbol.warning, text: text)
    }
}
#endif
