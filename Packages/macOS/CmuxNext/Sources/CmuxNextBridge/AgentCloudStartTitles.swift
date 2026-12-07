public import CmuxNextCompat
public import CmuxNextDaemon
import Foundation
public import Observation

/// The title a Cloud chat start lends its tabs (2026-11-10: a Cloud chat's row read "workspace-6" with no cloud mark
/// and its tab "New Tab" while the start ran). From the Send, the New Tab page that sent reads as the chat it starts:
/// its tab and its workspace's row take the prompt's gist, as a local chat's do from its first prompt (only the tab
/// wears the cloud; a sidebar row never does, cmux#55668). Once the chat opens on its machine the title moves
/// to that chat's tab, which keeps it until its chat has a title of its own on this Mac.
///
/// Each tab is held weakly by its record's identity: a closed tab's entry never names a later tab.
/// The app owns one (`AppServices.cloudStartTitles`): the start's runner writes it, the tab strip, the sidebar row
/// and the workspace name read it. Every write of a title goes through one place (`write`), which names each tab
/// whose title is another one after it (``rows``).
@MainActor @Observable
public final class AgentCloudStartTitles {
    private nonisolated struct Entry: Equatable {
        weak var tab: TabModel?
        let title: String
        static func == (lhs: Entry, rhs: Entry) -> Bool { lhs.tab === rhs.tab && lhs.title == rhs.title }
    }

    private nonisolated struct Mark: Equatable {
        weak var tab: TabModel?
        static func == (lhs: Mark, rhs: Mark) -> Bool { lhs.tab === rhs.tab }
    }

    // Each kept per tab (or per workspace) and observed one key at a time (`ObservedMap`): every tab's title and strip
    // item reads its own entry. As plain observed dictionaries, each Cloud Send, start, open and end rewrote them whole
    // (a `filter` assigns even when it drops nothing) and re-ran every tab title and strip item in the session.
    // Not sparse: a tab with no entry observes its own key too, so an entry that comes or goes (each Send, open and end)
    // wakes that tab's readers only. A read makes the key's key path; ``begin(_:task:untitled:)`` drops those of tabs
    // with no entry.
    @ObservationIgnored private let titles = ObservedMap<ObjectIdentifier, Entry>()
    /// The titles handed to the chats starts opened on their machines (``hand(from:to:)``), by the chat tab's resource id
    /// (`tab_` and random hex, unique on every machine): a store that rebuilds the chat's pane makes a new record for the
    /// same tab, which keeps its title (cmux#55540). A tab with no resource id yet is held by its record only. The latest
    /// ``handedKept`` are kept; a chat open that long has its own title.
    @ObservationIgnored private let handed = ObservedMap<String, String>()
    /// Each handed chat's tab id (``handed``'s keys), to name the tab when its title leaves past ``handedKept``.
    @ObservationIgnored private var handedTabs: [String: String] = [:]
    @ObservationIgnored private var handedOrder: [String] = []
    static let handedKept = 32
    /// New Tab pages whose Send started a Cloud chat (cmux#51000): marked from the Send, kept when the start fails (its
    /// page shows the failure and Retry), cleared once the chat shows in place (``CloudFrontedChats`` marks it then).
    @ObservationIgnored private let cloudSends = ObservedMap<ObjectIdentifier, Mark>()
    /// Mac tabs that show the chat their start opened in place (``opened(_:)``, `CloudFrontedChats`): each keeps its start's
    /// title, which ``title(of:showing:untitled:)`` reads until the chat has a title of its own (cmux#55540). A Mac tab is
    /// this Mac's own record, so the title holds whatever the chat's machine does to its record of the chat.
    @ObservationIgnored private let inPlace = ObservedMap<ObjectIdentifier, Bool>()
    /// New Cloud Chat's own workspaces (cmux#45947): each row reads as Cloud from the click, before a Send names its chat.
    @ObservationIgnored private let cloudWorkspaces = ObservedMap<String, Bool>()

    /// Where a title lent or taken back says whose sidebar row changed.
    public let rows: WorkspaceRowChanges

    public init(rows: WorkspaceRowChanges) { self.rows = rows }

    #if DEBUG
    /// Titles whose row changes nobody hears (tests).
    public convenience init() { self.init(rows: WorkspaceRowChanges()) }
    #endif

    /// The one write of the titles (``titles``, ``handed``, ``inPlace``): runs `body`, which concerns `tabs`, and names
    /// each of them whose title (``title(of:)``, ``inPlaceTitle(of:)``) is another one after it.
    private func write(_ tabs: TabModel..., body: () -> Void) {
        let before = tabs.map { [title(of: $0), inPlaceTitle(of: $0)] }
        body()
        for (tab, was) in zip(tabs, before) where was != [title(of: tab), inPlaceTitle(of: tab)] { rows.changed(tab: tab.id) }
    }

    /// The title `tab` reads while it starts a Cloud chat, or shows the chat one started; nil for any other tab.
    public func title(of tab: TabModel) -> String? {
        if let entry = titles[ObjectIdentifier(tab)], entry.tab === tab { return inPlace[ObjectIdentifier(tab)] == true ? nil : entry.title }
        return tab.resourceID.flatMap { handed[$0.rawValue] }
    }

    /// The start's title Mac tab `mac` keeps while it shows the chat that start opened in place; nil for any other tab.
    public func inPlaceTitle(of mac: TabModel) -> String? {
        guard inPlace[ObjectIdentifier(mac)] == true, let entry = titles[ObjectIdentifier(mac)], entry.tab === mac else { return nil }
        return entry.title
    }

    /// What Mac tab `mac`, showing Cloud chat `chat` in place, reads: its start's title (``inPlaceTitle(of:)``) until the chat has a
    /// title of its own here (a name the person gave it, its turns' title, or a title its record carries other than the blank page's
    /// or `untitled`, the chat tab's default). The chat's record read "Agent" and the tab with it (cmux#55540).
    public func title(of mac: TabModel, showing chat: TabModel, untitled: String, turns: AgentTurnStateStore = .shared) -> String? {
        guard let title = inPlaceTitle(of: mac), chat.name?.isEmpty ?? true, chat.agentSession.flatMap(turns.title(for:)) == nil else { return nil }
        let own = chat.displayTitle
        return own.isEmpty || own == untitled || TabItemMapping.isBlankPageAddress(own) ? title : nil
    }

    /// Whether `tab` is a New Tab page whose Send is starting a Cloud chat (or a chat one started).
    public func startsInCloud(_ tab: TabModel) -> Bool { title(of: tab) != nil }

    /// Whether workspace `id` is one New Cloud Chat opened for its chat (``beginWorkspace(_:)``), until its start ends.
    public func startsInCloud(workspace id: String) -> Bool { cloudWorkspaces[id] == true }

    /// New Cloud Chat opened workspace `id` for its chat: its tab wears the cloud from now (``marksCloud(_:workspace:)``).
    public func beginWorkspace(_ id: String) { cloudWorkspaces[id] = true }

    /// The start in workspace `id` ended: on its machine the chat has a row of its own, and on this Mac it is a local chat.
    public func endWorkspace(_ id: String?) { if let id { cloudWorkspaces[id] = nil } }

    /// The Send of `tab` starts a Cloud chat whose first prompt is `task`; `untitled` when it names nothing (only attachments).
    public func begin(_ tab: TabModel, task: String, untitled: String) {
        write(tab) {
            // Entries of closed tabs go; an entry that stays is not written (an equal write notifies nobody).
            titles.compact { [titles] in titles.value(of: $0)?.tab != nil }
            inPlace.compact { [titles] in titles.value(of: $0) != nil && $0 != ObjectIdentifier(tab) }
            titles[ObjectIdentifier(tab)] = Entry(tab: tab, title: Self.title(task: task) ?? untitled)
        }
        cloudSends.compact { [cloudSends] in cloudSends.value(of: $0)?.tab != nil }
        cloudSends[ObjectIdentifier(tab)] = Mark(tab: tab)
    }

    /// Whether `tab`'s Send started a Cloud chat that is starting or failed (``begin(_:task:untitled:)`` until ``opened(_:)``):
    /// its tab shows the cloud (cmux#51000). Only the tab strip reads it; no sidebar row draws a cloud.
    public func sentToCloud(_ tab: TabModel) -> Bool { cloudSends[ObjectIdentifier(tab)]?.tab === tab }

    /// Whether `tab`, in workspace `workspace`, wears the cloud while it is a Cloud chat not yet shown in place (cmux#51000): its Send started
    /// one (``sentToCloud(_:)``), or New Cloud Chat opened its workspace for it (``startsInCloud(workspace:)``), from the click, before any Send.
    public func marksCloud(_ tab: TabModel, workspace: String?) -> Bool {
        sentToCloud(tab) || workspace.map { startsInCloud(workspace: $0) } == true
    }

    /// The person pressed Send on `tab` with Cloud picked (its gesture, before the start reaches the runner, cmux#51000): its tab wears the
    /// cloud from now, as ``begin(_:task:untitled:)`` marks it.
    public func sending(_ tab: TabModel) {
        cloudSends.compact { [cloudSends] in cloudSends.value(of: $0)?.tab != nil }
        cloudSends[ObjectIdentifier(tab)] = Mark(tab: tab)
    }

    /// `tab`'s start opened its chat, which now shows in place: the front marks it from here (``sentToCloud(_:)`` ends), and
    /// the tab keeps its start's title for that chat (``inPlaceTitle(of:)``), past ``end(_:)``.
    public func opened(_ tab: TabModel) {
        cloudSends[ObjectIdentifier(tab)] = nil
        if titles[ObjectIdentifier(tab)]?.tab === tab, inPlace[ObjectIdentifier(tab)] != true { write(tab) { inPlace[ObjectIdentifier(tab)] = true } }
    }

    /// The start of `tab` ended (refused, failed or handed over): it reads as its page again. A tab that shows its chat in place
    /// keeps the title for that chat.
    public func end(_ tab: TabModel) {
        guard inPlace[ObjectIdentifier(tab)] != true else { return }
        if titles[ObjectIdentifier(tab)] != nil { write(tab) { titles[ObjectIdentifier(tab)] = nil } }
    }

    /// The chat opened as `opened` on its machine: it takes the title `origin` reads. `origin` keeps it until its start
    /// ends (``end(_:)``, after the Mac tab shows the chat in place or closes): ending it here left the Mac tab "New Tab"
    /// and its row "workspace-NNN" while the chat's page painted (cmux#55540).
    public func hand(from origin: TabModel, to opened: TabModel) {
        guard let title = title(of: origin) else { return }
        write(opened) {
            titles[ObjectIdentifier(opened)] = Entry(tab: opened, title: title)
            guard let id = opened.resourceID?.rawValue else { return }
            if handed[id] == nil { handedOrder.append(id) }
            handed[id] = title
            handedTabs[id] = opened.id
        }
        while handedOrder.count > Self.handedKept {
            // The chat that long open loses the lent title: its tab reads its own from now.
            let left = handedOrder.removeFirst()
            handed[left] = nil
            if let tab = handedTabs.removeValue(forKey: left) { rows.changed(tab: tab) }
        }
    }

    /// The title a start whose first prompt is `task` reads as: the prompt's naming line, as acpmux titles a chat by it.
    public nonisolated static func title(task: String) -> String? {
        AgentTurnStates.promptGist(task).flatMap { $0.isEmpty ? nil : $0 }
    }
}
