public import CmuxNextBridge
public import CmuxNextDaemon
public import Foundation
import CmuxNextBrowserCore

/// Reads what `WorkspaceAutoName` needs from the app's live sources: the
/// setting, the Debug Settings variant and a front tab's names. Reading in an
/// observation tracks each source, so the sidebar row and the persisted
/// name follow a chat getting its title, a page loading or a terminal's
/// title changing. The app supplies what only it knows: the setting, its New
/// Tab pages, its rendered browser pages and `TabMoves.nameInput`.
@MainActor
public struct WorkspaceAutoNameReader {
    /// A browser tab's live page, when the app renders it.
    public typealias LivePage = (title: String?, url: URL?)

    /// `workspaces.autoName`.
    let enabled: @MainActor () -> Bool
    /// Whether an agent tab still shows the New Tab page.
    let isNewTabPage: @MainActor (TabModel) -> Bool
    let livePage: @MainActor (TabModel) -> LivePage?
    /// An incognito browser tab's in-memory title; nil for a tab that is not incognito.
    let incognitoTitle: @MainActor (TabModel) -> String??
    /// What `NewWorkspaceName` reads of a terminal tab.
    let terminal: @MainActor (TabModel) -> NewWorkspaceName.Tab
    let turns: AgentTurnStateStore
    /// The last name each row's front tab gave it.
    let hold: WorkspaceAutoNameHold
    /// Whether an old daemon's missing provenance may use `~` or an empty name as automatic.
    let allowsLegacyDefaults: @MainActor (WorkspaceModel) -> Bool
    /// The title an unnamed workspace whose shell idles at its home reads (a Cloud machine's "Terminal",
    /// `SidebarMapping.homeShellName`); nil for a machine whose home folder names its rows.
    let homeShellTitle: @MainActor (WorkspaceModel) -> String?
    /// Whether a workspace is on this Mac, where only this account's home is a home (`SidebarMapping.namesHome`).
    let onThisMac: @MainActor (WorkspaceModel) -> Bool
    /// The title a Cloud chat start lends the New Tab page that sent it, and the chat it opened (`AgentCloudStartTitles`).
    let cloudStarts: AgentCloudStartTitles
    /// The Cloud tab a Mac tab shows in place (the app's `CloudFrontedChats`), nil for any other tab: the row of a
    /// Mac tab that turned into a Cloud chat reads as that chat (cmux#55540), never as its own New Tab page.
    let shown: @MainActor (TabModel) -> TabModel?

    /// - Parameters:
    ///   - enabled: `workspaces.autoName`.
    ///   - isNewTabPage: whether an agent tab still shows the New Tab page.
    ///   - livePage: a browser tab's rendered page.
    ///   - incognitoTitle: an incognito tab's title (`.some`), nil for other tabs.
    ///   - terminal: a terminal tab as `NewWorkspaceName` reads it.
    ///   - turns: the chat titles (`AgentTurnStateStore.shared`).
    ///   - hold: the names rows keep while their front tab's is unknown; the
    ///     app's one (`AppServices.autoNameHold`), since it builds a reader per row it maps.
    ///   - homeShellTitle: what an unnamed workspace whose shell idles at its home reads, by its machine.
    ///   - onThisMac: whether a workspace is on this Mac (its home is this account's, not any `/Users/<name>`).
    ///   - cloudStarts: the titles of Cloud chat starts (the app's `AppServices.cloudStartTitles`).
    ///   - shown: the Cloud tab a Mac tab shows in place, if it shows one.
    public init(enabled: @escaping @MainActor () -> Bool, isNewTabPage: @escaping @MainActor (TabModel) -> Bool,
                livePage: @escaping @MainActor (TabModel) -> LivePage?, incognitoTitle: @escaping @MainActor (TabModel) -> String??,
                terminal: @escaping @MainActor (TabModel) -> NewWorkspaceName.Tab, turns: AgentTurnStateStore = .shared,
                hold: WorkspaceAutoNameHold, allowsLegacyDefaults: @escaping @MainActor (WorkspaceModel) -> Bool = { _ in true },
                homeShellTitle: @escaping @MainActor (WorkspaceModel) -> String? = { _ in nil },
                onThisMac: @escaping @MainActor (WorkspaceModel) -> Bool = { _ in false },
                cloudStarts: AgentCloudStartTitles,
                shown: @escaping @MainActor (TabModel) -> TabModel? = { _ in nil }) {
        self.enabled = enabled
        self.isNewTabPage = isNewTabPage
        self.livePage = livePage
        self.incognitoTitle = incognitoTitle
        self.terminal = terminal
        self.turns = turns
        self.hold = hold
        self.allowsLegacyDefaults = allowsLegacyDefaults
        self.homeShellTitle = homeShellTitle
        self.onThisMac = onThisMac
        self.cloudStarts = cloudStarts
        self.shown = shown
    }

    /// The rule as `workspaces.autoName` and `workspaces.autoName.variant` set it now.
    public var rule: WorkspaceAutoName {
        WorkspaceAutoName(enabled: enabled(), variant: WorkspaceAutoNameTunables.variant.value)
    }

    /// The name the sidebar row of `workspace` shows while `tab` fronts it
    /// (`WorkspaceAutoName.label`). `work` is the tab a browser front tab
    /// yields its name to (`SidebarMapping.FaceTabs.work`).
    ///
    /// The same front tab that named the row keeps naming it while its own
    /// name is briefly unknown (`WorkspaceAutoNameHold`): a chat whose title
    /// the turn store has not read yet (a relaunch, a watch reconnect, a tree
    /// resync) never drops the row back to the daemon's `workspace-N`.
    public func label(_ workspace: WorkspaceModel, front tab: TabModel, work: TabModel?) -> String? {
        let rule = self.rule
        // The sidebar page face, titlebar and palette all read this label. Only the face
        // chat supplies naming facts; never promote a background chat or a raw prompt.
        let sent = tab.kind == .browser ? (work ?? tab) : tab
        // A Mac tab showing a Cloud chat in place names the row as that chat; until the chat has a title of its
        // own, as the start's prompt, which stays with the Mac tab (cmux#55540).
        let face = shown(sent) ?? sent
        if let session = face.agentSession, !isNewTabPage(face) {
            let allowsLegacyDefaults = self.allowsLegacyDefaults(workspace)
            let protectedName = WorkspaceAutoName.isUserNamed(name: workspace.name, title: workspace.title,
                                                               nameSource: workspace.nameSource,
                                                               nameRevision: workspace.nameRevision,
                                                               allowsLegacyDefaults: allowsLegacyDefaults)
            let sessionName = turns.sessionName(for: session)
            let givenName = NewWorkspaceName.clean(turns.displayName(for: session))
            // A rename moves the session's old name into `formerNames`: a workspace its launcher named after the
            // agent still reads as the agent's name now, never frozen on the name it had at launch.
            // acpmux keeps only a few former names, so the hold remembers a match once seen (`WorkspaceAutoNameHold`).
            var formerNames = turns.formerNames(for: session)
            // Another machine's names never unlock a name the person gave the workspace (cmux#55668).
            // A workspace pinned to the chat's name (revision 1, `agents chat new --name`) follows once the chat
            // is renamed off that name; while the chat still has it, it stays pinned (`isFormerSessionName`).
            let matches = workspace.nameRevision == 0
                ? SidebarMapping.isSessionNamed(workspace.name, sessionName: sessionName, displayName: givenName,
                                                formerSessionNames: formerNames)
                : SidebarMapping.isFormerSessionName(workspace.name, sessionName: sessionName, displayName: givenName,
                                                     formerSessionNames: formerNames)
            let launcherNamed = sessionName != nil && !turns.namesAreRemote(session)
                && hold.launcherNamed(workspace: workspace.id, name: workspace.name, session: session.session ?? "",
                                      matches: matches)
            if launcherNamed, !formerNames.contains(workspace.name) { formerNames.append(workspace.name) }
            let mayName = (workspace.title ?? "").isEmpty && (!protectedName || launcherNamed)
            guard rule.enabled, mayName else { hold.forget(workspace: workspace.id); return nil }
            let task = (turns.detail(for: session)?.prompt ?? face.agent?.lastPrompt)
                .flatMap { AgentTurnStates.promptGist($0, requiringTitleHeader: true) }
                .flatMap(NewWorkspaceName.clean)
            // The hold remembers only trusted titles, never the prompt-based turns.title.
            let candidate = SidebarMapping.agentRowTitle(
                workspaceTitle: "", workspaceName: workspace.name,
                workspaceNameSource: workspace.nameSource, workspaceNameRevision: workspace.nameRevision,
                explicitWorkspaceTitle: workspace.title, sessionName: sessionName,
                displayName: NewWorkspaceName.clean(turns.displayName(for: session)),
                formerSessionNames: formerNames,
                chatTitle: NewWorkspaceName.clean(turns.generatedTitle(for: session)),
                explicitChatTitle: NewWorkspaceName.clean(face.name), taskSummary: task)
            // A chat with none of those (an unnamed session whose title was never generated) reads
            // as its tab does, never as the daemon's `workspace-N` (Leo, 2026-11-05: "this workspace
            // didn't inherit the agent chat name"). A live label only: it is never held or persisted.
            return hold.settle(workspace: workspace.id, namer: Self.namer(face, work: nil),
                               label: candidate.isEmpty ? nil : candidate)
                ?? NewWorkspaceName.clean(SidebarMapping.shortSessionName(sessionName))
                ?? turns.title(for: session).flatMap { AgentTurnStates.promptGist($0) }.flatMap(NewWorkspaceName.clean)
                // A Cloud chat this Mac started reads as its first prompt until its chat has a title here (`AgentCloudStartTitles`).
                ?? (cloudStarts.title(of: face) ?? cloudStarts.inPlaceTitle(of: sent)).flatMap(NewWorkspaceName.clean)
        }
        let legacyDefaults = self.allowsLegacyDefaults(workspace)
        let label = rule.label(name: workspace.name, title: workspace.title, front: front(tab), anchor: work.flatMap { front($0) },
                               nameSource: workspace.nameSource, nameRevision: workspace.nameRevision,
                               allowsLegacyDefaults: legacyDefaults)
        guard rule.enabled, !WorkspaceAutoName.isUserNamed(name: workspace.name, title: workspace.title,
                                                           nameSource: workspace.nameSource, nameRevision: workspace.nameRevision,
                                                           allowsLegacyDefaults: legacyDefaults) else {
            hold.forget(workspace: workspace.id)
            return label
        }
        // A Cloud start's title is held apart from the page's own (none): a failed start's page never keeps it.
        let namer = Self.namer(tab, work: work) + (cloudStarts.startsInCloud(face) ? "|cloud-start" : "")
        return hold.settle(workspace: workspace.id, namer: namer, label: label)
    }

    /// What names a row: the tab (with the chat it shows, so a new chat in the same tab starts
    /// unnamed) and the work tab a browser front tab yields to.
    private static func namer(_ tab: TabModel, work: TabModel?) -> String {
        [tab, work].map { tab in tab.map { $0.id + "@" + ($0.agentSession?.session ?? "") } ?? "" }.joined(separator: "|")
    }

    /// What `tab` gives a workspace it fronts: an agent chat its chat's
    /// title (none for a New Tab page), a browser its page's, a terminal
    /// what a workspace made from it would take. A page, app or Home
    /// conversation tab gives nothing (nil): its record is titled `about:blank`.
    public func front(_ tab: TabModel) -> WorkspaceAutoName.Front? {
        // The persisted name (`WorkspaceAutoNamer`) reads a Mac tab showing a Cloud chat as that chat too (cmux#55668).
        if let chat = shown(tab) { return front(chat) }
        if let session = tab.agentSession {
            // A page whose Send starts a Cloud chat reads as that chat from the Send (`AgentCloudStartTitles`).
            if isNewTabPage(tab) { return .chat(userName: nil, title: cloudStarts.title(of: tab)) }
            return .chat(userName: tab.name, title: turns.title(for: session), generatedTitle: turns.generatedTitle(for: session))
        }
        if tab.kind == .conversation || tab.page != nil || tab.appTab != nil { return nil }
        guard tab.kind == .browser else { return .terminal(terminal(tab)) }
        if let incognito = incognitoTitle(tab) { return .browser(title: incognito, offTheRecord: true) }
        return .browser(title: pageTitle(tab), offTheRecord: false)
    }

    /// The name a workspace made from `tab` takes (`TabMoves.toNewWorkspace`: a drag, a tear-off
    /// into its own window, Move Pane): an agent chat its user name, else its chat's real title
    /// (none for a New Tab page or a chat titled only by its first prompt: a name written now
    /// lasts, so those keep the daemon's name and read as the chat live, `displayName`), any
    /// other tab what `NewWorkspaceName.forTab` gives it. A chat tab's record carries no title or
    /// folder, so read as a terminal it named nothing and the window read "workspace-41".
    public func newWorkspaceName(_ tab: TabModel) -> String? {
        guard let session = tab.agentSession else { return NewWorkspaceName.forTab(terminal(tab)) }
        if isNewTabPage(tab) { return nil }
        return NewWorkspaceName.clean(tab.name) ?? NewWorkspaceName.clean(turns.generatedTitle(for: session))
    }

    /// What a window's titlebar names `workspace`, whose front tab is `front`: its sidebar row's
    /// name (`AppServices.sidebarPageFace`), so while it keeps the daemon's default name it reads
    /// as its front tab (as `work`, the row's work tab, while the front is a page beside it),
    /// else its own name.
    public func displayName(_ workspace: WorkspaceModel, front: TabModel?, work: TabModel? = nil) -> String {
        guard let front else { return workspace.displayName }
        return label(workspace, front: front, work: work) ?? workspace.displayName
    }

    /// What a window's titlebar names `workspace`, whose panes show the tabs `selectedTab` picks
    /// (the window's selection): `displayName` for the one tab its sidebar row reads
    /// (`SidebarMapping.FaceTabs.face`): its agent chat while the front is an idle shell (`FaceTabs.label`). An unnamed
    /// workspace whose shell idles at its home reads as its row does (`SidebarMapping.homeShellName`, #36283).
    public func titlebarName(_ workspace: WorkspaceModel, selectedTab: (PaneModel) -> String?) -> String {
        let tabs = workspace.screens.flatMap(\.panes).flatMap(\.tabs)
        let newTabPages = Set(tabs.filter { isNewTabPage($0) }.map(\.id))
        let face = SidebarMapping.shared.faceTabs(workspace, selectedTab: selectedTab, newTabPages: newTabPages).face
        let name = displayName(workspace, front: face)
        return SidebarMapping.homeShellName(homeShellTitle(workspace), workspace: workspace, label: name, face: face,
                                            home: onThisMac(workspace) ? SidebarMapping.shared.home : nil) ?? name
    }

    /// A browser tab's title as a workspace name: the tab's user name, else
    /// its page title (live, else recorded) unless it only repeats the
    /// address, else its host without `www.` (`NewWorkspaceName.forTab`).
    private func pageTitle(_ tab: TabModel) -> String? {
        func clean(_ text: String?) -> String? {
            let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }
        if let name = clean(tab.name) { return name }
        let page = livePage(tab)
        let url = page?.url ?? tab.url.flatMap(URL.init(string:))
        // The New Tab page is "New Tab", as its tab reads, never its address's host ("newtab"; Lucas 2026-11-14). The live
        // page's address only when there is one: the saved address lags a navigation by up to 500 ms.
        if BrowserNewTabPage.isNewTabPage(url) {
            return NewWorkspaceName.newTabName
        }
        for candidate in [page?.title, tab.titleText] {
            guard let title = clean(candidate), title != clean(url?.absoluteString), title != clean(tab.url) else { continue }
            return title
        }
        return url?.host().map { $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0 }
    }
}

#if DEBUG
extension WorkspaceAutoNameReader {
    /// A reader with no Cloud chat starts (tests). A Release build has no such init, so the app's reader cannot
    /// miss the app's titles.
    public init(enabled: @escaping @MainActor () -> Bool, isNewTabPage: @escaping @MainActor (TabModel) -> Bool,
                livePage: @escaping @MainActor (TabModel) -> LivePage?, incognitoTitle: @escaping @MainActor (TabModel) -> String??,
                terminal: @escaping @MainActor (TabModel) -> NewWorkspaceName.Tab, turns: AgentTurnStateStore = .shared,
                hold: WorkspaceAutoNameHold, allowsLegacyDefaults: @escaping @MainActor (WorkspaceModel) -> Bool = { _ in true },
                homeShellTitle: @escaping @MainActor (WorkspaceModel) -> String? = { _ in nil },
                onThisMac: @escaping @MainActor (WorkspaceModel) -> Bool = { _ in false },
                shown: @escaping @MainActor (TabModel) -> TabModel? = { _ in nil }) {
        self.init(enabled: enabled, isNewTabPage: isNewTabPage, livePage: livePage, incognitoTitle: incognitoTitle, terminal: terminal,
                  turns: turns, hold: hold, allowsLegacyDefaults: allowsLegacyDefaults, homeShellTitle: homeShellTitle, onThisMac: onThisMac,
                  cloudStarts: AgentCloudStartTitles(), shown: shown)
    }
}
#endif
