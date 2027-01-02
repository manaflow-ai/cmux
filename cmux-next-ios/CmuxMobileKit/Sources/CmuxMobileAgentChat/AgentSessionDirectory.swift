#if os(iOS)
import CmuxMobileModel
import CmuxSpinner
import SwiftUI
import UIKit

/// Owns one `AgentChatStore` per agent tab so the chat, Home and Feed share
/// session state (answering in the Feed updates the open chat). Live data
/// (`LiveCoordinator`) replaces `makeSource` with acpmux sources; until then a
/// tab says it is not connected. Scripted mock sessions exist only in DEBUG
/// builds with mock data on.
@MainActor
@Observable
public final class AgentSessionDirectory {
    public static let shared = AgentSessionDirectory()
    /// A cache, filled while a view body reads it: not observed, or the
    /// first read of a tab would invalidate every view that read it (each
    /// `AgentChatStore` is observable itself). `generation` tells readers
    /// when a store was replaced (`invalidate`).
    @ObservationIgnored private var stores: [String: AgentChatStore] = [:]
    private var generation = 0
    public var makeSource: (AgentSessionSummary) -> any AgentSessionSource = { summary in
        #if DEBUG
        if DeveloperOptions.mockContentEnabled {
            // Tabs made on the phone ("New session") start empty.
            return MockAgentSession(summary: summary, richFirstTurn: summary.harness == "claude", history: summary.name != "New session")
        }
        #endif
        return DisconnectedAgentSource(summary: summary)
    }

    /// New Agent Chat from Shortcuts with a prompt: the message waits for the chat of the
    /// workspace it made (`workspaceID`, the placeholder's id until the Mac names it) and goes
    /// into that chat's composer, unsent, once. One left over (the person went elsewhere) is
    /// dropped after `expiresAt`.
    public struct NewChatDraft: Sendable {
        public var workspaceID: String
        public var text: String
        public var expiresAt: Date

        public init(workspaceID: String, text: String, expiresAt: Date) {
            self.workspaceID = workspaceID
            self.text = text
            self.expiresAt = expiresAt
        }
    }

    @ObservationIgnored public var newChatDraft: NewChatDraft?

    /// The composer's picker for a chat this phone opens before its Mac made it, with the Mac's
    /// choices for `harness` (nil: the Mac's default agent) on Mac `macID`; nil when the app can't
    /// read them (live data sets it).
    @ObservationIgnored public var newChatPicker: (@MainActor (_ macID: String, _ harness: String?) -> NewChatPicker?)?

    /// What the chat composer's folder chip offers before the first message on Mac `macID` (named
    /// `macName`): the Mac's recent folders and, where its folders can be browsed, the folder browser
    /// (its Use This Folder hands the folder back through `choose`). nil: the chip lists only the
    /// chat's own folder (the app sets it; the Workspaces list's inline composer reads the same).
    @ObservationIgnored public var folderChoices: (@MainActor (_ macID: String, _ macName: String) -> ChatFolderChoices)?

    /// The draft for the chat of workspace `id` (`resolve` maps a placeholder's id to the Mac's),
    /// taken once; nil when there is none for it, or it is too old.
    public func takeNewChatDraft(for id: String, now: Date = Date(), resolve: (String) -> String) -> String? {
        guard let draft = newChatDraft else { return nil }
        if draft.expiresAt < now {
            newChatDraft = nil
            return nil
        }
        guard resolve(draft.workspaceID) == resolve(id) else { return nil }
        newChatDraft = nil
        return draft.text
    }

    public init() {}

    /// The signed-in account's id (live data sets it): what this phone keeps on disk for a chat
    /// outside its store is kept under it (its grid card's picture). Nil: no account.
    @ObservationIgnored public var accountID: (@MainActor () -> String?)?

    /// A tab's store key: tab ids (`s<surface>`) repeat across Macs, so a
    /// tab of a known Mac is keyed with it.
    public static func key(id: String, macID: String) -> String {
        macID.isEmpty ? id : "\(macID)\u{1}\(id)"
    }

    /// Which kept chats were used most recently: past ``RecentChatCap/limit`` (pinned and on-screen
    /// chats aside) the least recently used is let go, its source with it, so a link up re-reads a
    /// few dozen chats, not every chat touched this launch. Its row stays; opening it loads it again.
    @ObservationIgnored private(set) var recency = RecentChatCap()
    /// Chats pinned on the Mac (the workspace or the tab): kept whatever their recency.
    @ObservationIgnored private var pinnedKeys: Set<String> = []

    /// The cap on kept chats (tests set a small one).
    public func setKeptLimit(_ limit: Int) {
        recency = RecentChatCap(limit: limit)
        for key in stores.keys { recency.touch(key) }
        trimToRecent()
    }

    /// Redials a Mac by id (the shell sets it to the live link's retry while signed in): a chat of a
    /// known Mac takes it as its toast's Retry (``AgentChatStore/reconnect``), so its connection
    /// line may show after the link's grace. Nil: no Retry, and the line waits the shared bound.
    @ObservationIgnored public var reconnect: (@MainActor (String) -> Void)? {
        didSet { for store in stores.values { wireReconnect(store, macID: store.summary.macID) } }
    }

    private func wireReconnect(_ store: AgentChatStore, macID: String) {
        guard let reconnect, !macID.isEmpty else {
            store.reconnect = nil
            return
        }
        store.reconnect = { reconnect(macID) }
    }

    /// `pinned`: the chat is pinned on the Mac, so it stays loaded past the cap.
    public func store(for summary: AgentSessionSummary, pinned: Bool = false) -> AgentChatStore {
        _ = generation
        let key = Self.key(id: summary.id, macID: summary.macID)
        if pinned { pinnedKeys.insert(key) } else { pinnedKeys.remove(key) }
        recency.touch(key)
        if let store = stores[key] { return store }
        let store = AgentChatStore(source: makeSource(summary))
        wireReconnect(store, macID: summary.macID)
        // Kept for the tab while the person is elsewhere: it spills and answers memory warnings
        // on its own, as the chat on screen does.
        store.boundsMemoryOffScreen()
        stores[key] = store
        trimToRecent()
        return store
    }

    /// Lets go of the least recently used chats past the cap. A chat on screen, pinned, or holding
    /// a draft that came back (``AgentChatStore/returnedDraft``) stays. No `generation` change: a
    /// view still holding a dropped store keeps it until it goes, and nothing on screen re-reads.
    private func trimToRecent() {
        let drop = recency.evictions(kept: stores.keys) { [stores, pinnedKeys] key in
            guard let store = stores[key] else { return false }
            return pinnedKeys.contains(key) || store.isShown || store.returnedDraft != nil
        }
        for key in drop {
            stores.removeValue(forKey: key)
            recency.forget(key)
        }
    }

    /// Every chat loaded in this launch (notification previews save their last messages).
    public var loadedStores: [AgentChatStore] { Array(stores.values) }

    public func existingStore(id: String, macID: String = "") -> AgentChatStore? {
        _ = generation
        return stores[Self.key(id: id, macID: macID)]
    }

    /// `store` is the tab's chat from now on (a tab this phone opened before its Mac made it).
    public func adopt(_ store: AgentChatStore, id: String, macID: String = "") {
        wireReconnect(store, macID: macID)
        stores[Self.key(id: id, macID: macID)] = store
        generation += 1
    }

    /// Forgets the tab's store; the next `store(for:)` builds one from
    /// `makeSource` again (the tab's session changed on the Mac).
    public func invalidate(id: String, macID: String = "") {
        let key = Self.key(id: id, macID: macID)
        recency.forget(key)
        guard stores.removeValue(forKey: key) != nil else { return }
        generation += 1
    }

    /// Sign-out: no account's chats stay in memory (notification previews save `loadedStores`, and a
    /// later sign-in must not meet a store bound to the old account's link).
    public func removeAll() {
        recency.forgetAll()
        pinnedKeys.removeAll()
        guard !stores.isEmpty else { return }
        stores.removeAll()
        generation += 1
    }

    public func store(workspace: Workspace, tab: WorkspaceTab, macName: String) -> AgentChatStore {
        store(for: AgentSessionSummary(
            id: tab.id, name: tab.subtitle ?? tab.title, harness: tab.harness ?? "claude", agentName: tab.title,
            cwd: workspace.directory, workspaceTitle: workspace.title, macName: macName, branch: workspace.branch,
            status: tab.agentStatus.map { $0 == .waiting ? .waiting : .running } ?? .idle,
            macID: workspace.macID
        ), pinned: workspace.isPinned || tab.isPinned)
    }
}

/// A navigation value that opens an agent tab's chat.
public struct AgentChatDestination: Hashable, Sendable {
    public var workspaceID: String
    public var tabID: String

    public init(workspaceID: String, tabID: String) {
        self.workspaceID = workspaceID
        self.tabID = tabID
    }
}

/// Resolves a destination against the app store and shows the chat.
public struct AgentChatDestinationView: View {
    let destination: AgentChatDestination
    @Environment(AppStore.self) private var appStore

    public init(destination: AgentChatDestination) {
        self.destination = destination
    }

    /// The tab and workspace last found, kept while the tab is missing from a reconnect's partial resync.
    private final class Remembered {
        var found: (workspace: Workspace, tab: WorkspaceTab)?
        /// What to show: the tab found now (kept), else the one last found unless it closed.
        func shown(_ now: (workspace: Workspace, tab: WorkspaceTab)?, closed: Bool) -> (workspace: Workspace, tab: WorkspaceTab)? {
            if let now { found = now; return now }
            return closed ? nil : found
        }
    }
    @State private var remembered = Remembered()
    /// The chat's composer, held here so a close can keep what was typed (`closed`).
    @State private var surface = AgentChatSurface()
    @Environment(\.dismiss) private var dismiss
    /// The tab stayed missing on a connected Mac past the grace: it closed.
    @State private var confirmedClosed = false

    private var current: (workspace: Workspace, tab: WorkspaceTab)? {
        guard let workspace = appStore.workspaces.first(where: { $0.id == destination.workspaceID }),
              let tab = workspace.tabs.first(where: { $0.id == destination.tabID }) else { return nil }
        return (workspace, tab)
    }

    public var body: some View {
        let found = current
        if let shown = remembered.shown(found, closed: confirmedClosed) {
            let mac = appStore.teams.flatMap(\.macs).first { $0.id == shown.workspace.macID }?.name ?? "Mac"
            AgentChatScreen(store: AgentSessionDirectory.shared.store(workspace: shown.workspace, tab: shown.tab, macName: mac),
                            surface: surface)
                .onAppear { appStore.noteOpened(tabID: shown.tab.id, in: shown.workspace.id) }
                .task(id: found == nil ? (linkUp(shown.workspace.macID) ? 2 : 1) : 0) {
                    guard found == nil else { return }
                    // The Mac said it closed the tab (`AppStore.noteClosed`): back at once, and say so.
                    if let cause = appStore.closedTab(shown.tab.id, macID: shown.workspace.macID) {
                        return closed(shown, mac: mac, reason: .closed(cause))
                    }
                    // A reconnect can list the workspace without the tab for a few seconds: the chat
                    // stays, and goes back only once the tab stays missing on a connected Mac.
                    guard linkUp(shown.workspace.macID) else { return }
                    try? await Task.sleep(for: .seconds(10))
                    if !Task.isCancelled, current == nil, linkUp(shown.workspace.macID) { closed(shown, mac: mac, reason: .gone) }
                }
        } else if isLoading {
            // The workspaces are still on their way (a cold open from a notification): the
            // chat loads, it is not "closed".
            CmuxSpinner(label: Text("Loading chat…"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("agentChat.destination.loading")
        } else {
            // The tab closed on the Mac: its chat goes, as the Mac's tab does. No "closed" card in its
            // place (Aziz, 2026-12-03: "I never want to see it or anything that looks similar to it").
            Color.clear
                .accessibilityIdentifier("agentChat.destination.closed")
                .onAppear { dismiss() }
        }
    }

    /// The chat's tab closed: the screen goes back, and the screen it goes back to says what
    /// closed, keeping what was typed (Copy Text).
    private func closed(_ shown: (workspace: Workspace, tab: WorkspaceTab), mac: String, reason: CloseNotice.Reason) {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        // One slot: an older close's unsent text comes along (`replacing`).
        appStore.closeNotice = CloseNotice(subject: .tab, title: shown.tab.title, macName: mac, reason: reason, draft: surface.text,
                                           macID: shown.workspace.macID, subjectID: shown.tab.id).replacing(appStore.closeNotice)
        confirmedClosed = true
    }

    private func linkUp(_ macID: String) -> Bool {
        appStore.macConnection[macID].map { $0 == .connected } ?? true
    }

    /// The tab may still come: the team's data or a Mac's list is loading (or showing last-known
    /// rows while its link comes up). Only a live list that lacks the tab means it closed.
    private var isLoading: Bool {
        if appStore.teamDataState == .loading { return true }
        let workspace = appStore.workspaces.first { $0.id == destination.workspaceID }
        let macs = workspace.map { [$0.macID] } ?? Array(appStore.macData.keys)
        if workspace == nil, appStore.tracksMacData, appStore.macData.isEmpty { return true }
        return macs.contains { macID in
            switch appStore.macDataPhase(macID) {
            case .loading, .cached: true
            case .live, .empty, .failed, .offline, .idle: false
            }
        }
    }
}

extension View {
    /// Registers `AgentChatDestination` on the enclosing NavigationStack.
    public func agentChatDestinations() -> some View {
        navigationDestination(for: AgentChatDestination.self) { AgentChatDestinationView(destination: $0) }
    }
}
/// The folder chip's choices for one Mac (``AgentSessionDirectory/folderChoices``).
public struct ChatFolderChoices {
    /// The Mac's recent folders, newest first.
    public var recent: [String]
    /// The folder browser sheet for this Mac, whose Use This Folder calls `choose`; nil: no Browse
    /// Folders… (the person chose Don't Allow, or the Mac predates folder browsing).
    public var browser: (@MainActor (_ choose: @escaping @MainActor (String) -> Void) -> AnyView)?

    public init(recent: [String], browser: (@MainActor (_ choose: @escaping @MainActor (String) -> Void) -> AnyView)? = nil) {
        self.recent = recent
        self.browser = browser
    }
}
#endif
