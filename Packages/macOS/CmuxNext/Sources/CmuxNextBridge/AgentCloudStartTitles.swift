import CmuxNextCompat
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
/// and the workspace name read it.
///
/// Every agent tab's title reads this (`TabTitleResolver.untitled`), so each tab's reads observe its own entry
/// (``ObservedMap``, sparse: few tabs ever start a Cloud chat): a start of one tab re-runs no other starting tab's
/// title, and a write that adds or drops no tab (a retried Send, a second Send gesture) re-runs none at all. As whole
/// dictionaries and sets, one Cloud Send re-ran every agent tab's title in every workspace's control cache
/// (hang-watch ca1a7635cf, 4.1 s and 4.3 s on Leo's NIGHTLY). A tab with no entry observes each map's key set.
/// Slots of tabs whose start ended stay (one per start this run made); a gone tab's entry is dropped at the next start.
@MainActor @Observable
public final class AgentCloudStartTitles {
    private struct Entry: Equatable {
        weak var tab: TabModel?
        let title: String
        /// The tab shows the chat its start opened in place (``opened(_:)``, `CloudFrontedChats`): it keeps its start's
        /// title, which ``title(of:showing:untitled:)`` reads until the chat has a title of its own (cmux#55540). A Mac tab is
        /// this Mac's own record, so the title holds whatever the chat's machine does to its record of the chat. Kept in the
        /// tab's entry so its reads observe nothing another tab's ``opened(_:)`` writes.
        var inPlace = false

        static func == (lhs: Entry, rhs: Entry) -> Bool { lhs.tab === rhs.tab && lhs.title == rhs.title && lhs.inPlace == rhs.inPlace }
    }

    private struct Mark: Equatable {
        weak var tab: TabModel?
        static func == (lhs: Mark, rhs: Mark) -> Bool { lhs.tab === rhs.tab }
    }

    @ObservationIgnored private let titles = ObservedMap<ObjectIdentifier, Entry>(sparse: true)
    /// The titles handed to the chats starts opened on their machines (``hand(from:to:)``), by the chat tab's resource id
    /// (`tab_` and random hex, unique on every machine): a store that rebuilds the chat's pane makes a new record for the
    /// same tab, which keeps its title (cmux#55540). A tab with no resource id yet is held by its record only. The latest
    /// ``handedKept`` are kept; a chat open that long has its own title.
    @ObservationIgnored private let handed = ObservedMap<String, String>(sparse: true)
    @ObservationIgnored private var handedOrder: [String] = []
    static let handedKept = 32
    /// New Tab pages whose Send started a Cloud chat (cmux#51000): marked from the Send, kept when the start fails (its
    /// page shows the failure and Retry), cleared once the chat shows in place (``CloudFrontedChats`` marks it then).
    @ObservationIgnored private let cloudSends = ObservedMap<ObjectIdentifier, Mark>(sparse: true)
    /// New Cloud Chat's own workspaces (cmux#45947): each row reads as Cloud from the click, before a Send names its chat.
    @ObservationIgnored private let cloudWorkspaces = ObservedMap<String, Bool>(sparse: true)

    public init() {}

    /// The title `tab` reads while it starts a Cloud chat, or shows the chat one started; nil for any other tab.
    public func title(of tab: TabModel) -> String? {
        if let entry = titles[ObjectIdentifier(tab)], entry.tab === tab { return entry.inPlace ? nil : entry.title }
        return tab.resourceID.flatMap { handed[$0.rawValue] }
    }

    /// The start's title Mac tab `mac` keeps while it shows the chat that start opened in place; nil for any other tab.
    public func inPlaceTitle(of mac: TabModel) -> String? {
        guard let entry = titles[ObjectIdentifier(mac)], entry.tab === mac, entry.inPlace else { return nil }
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
    public func startsInCloud(workspace id: String) -> Bool { cloudWorkspaces[id] != nil }

    /// New Cloud Chat opened workspace `id` for its chat: its tab wears the cloud from now (``marksCloud(_:workspace:)``).
    public func beginWorkspace(_ id: String) { cloudWorkspaces[id] = true }

    /// The start in workspace `id` ended: on its machine the chat has a row of its own, and on this Mac it is a local chat.
    public func endWorkspace(_ id: String?) { if let id { cloudWorkspaces[id] = nil } }

    /// The Send of `tab` starts a Cloud chat whose first prompt is `task`; `untitled` when it names nothing (only attachments).
    public func begin(_ tab: TabModel, task: String, untitled: String) {
        dropGone()
        titles[ObjectIdentifier(tab)] = Entry(tab: tab, title: Self.title(task: task) ?? untitled) // not in place: a new start
        cloudSends[ObjectIdentifier(tab)] = Mark(tab: tab)
    }

    /// Whether `tab`'s Send started a Cloud chat that is starting or failed (``begin(_:task:untitled:)`` until ``opened(_:)``):
    /// its tab shows the cloud (cmux#51000). Only the tab strip reads it; no sidebar row draws a cloud.
    public func sentToCloud(_ tab: TabModel) -> Bool { cloudSends[ObjectIdentifier(tab)]?.tab === tab }

    /// Drops the entries of closed tabs (each write only of a key that has one, so a tab's readers hear their own).
    private func dropGone() {
        for (id, entry) in titles.entries where entry.tab == nil { titles[id] = nil }
        for (id, mark) in cloudSends.entries where mark.tab == nil { cloudSends[id] = nil }
    }

    /// Whether `tab`, in workspace `workspace`, wears the cloud while it is a Cloud chat not yet shown in place (cmux#51000): its Send started
    /// one (``sentToCloud(_:)``), or New Cloud Chat opened its workspace for it (``startsInCloud(workspace:)``), from the click, before any Send.
    public func marksCloud(_ tab: TabModel, workspace: String?) -> Bool {
        sentToCloud(tab) || workspace.map { startsInCloud(workspace: $0) } == true
    }

    /// The person pressed Send on `tab` with Cloud picked (its gesture, before the start reaches the runner, cmux#51000): its tab wears the
    /// cloud from now, as ``begin(_:task:untitled:)`` marks it.
    public func sending(_ tab: TabModel) {
        for (id, mark) in cloudSends.entries where mark.tab == nil { cloudSends[id] = nil }
        if cloudSends[ObjectIdentifier(tab)]?.tab !== tab { cloudSends[ObjectIdentifier(tab)] = Mark(tab: tab) }
    }

    /// `tab`'s start opened its chat, which now shows in place: the front marks it from here (``sentToCloud(_:)`` ends), and
    /// the tab keeps its start's title for that chat (``inPlaceTitle(of:)``), past ``end(_:)``.
    public func opened(_ tab: TabModel) {
        cloudSends[ObjectIdentifier(tab)] = nil
        if var entry = titles[ObjectIdentifier(tab)], entry.tab === tab { entry.inPlace = true; titles[ObjectIdentifier(tab)] = entry }
    }

    /// The start of `tab` ended (refused, failed or handed over): it reads as its page again. A tab that shows its chat in place
    /// keeps the title for that chat.
    public func end(_ tab: TabModel) {
        guard let entry = titles[ObjectIdentifier(tab)], !entry.inPlace else { return }
        titles[ObjectIdentifier(tab)] = nil
    }

    /// The chat opened as `opened` on its machine: it takes the title `origin` reads. `origin` keeps it until its start
    /// ends (``end(_:)``, after the Mac tab shows the chat in place or closes): ending it here left the Mac tab "New Tab"
    /// and its row "workspace-NNN" while the chat's page painted (cmux#55540).
    public func hand(from origin: TabModel, to opened: TabModel) {
        guard let title = title(of: origin) else { return }
        // A tab already shown in place stays so (the set this replaced kept it).
        titles[ObjectIdentifier(opened)] = Entry(tab: opened, title: title, inPlace: titles[ObjectIdentifier(opened)]?.inPlace ?? false)
        guard let id = opened.resourceID?.rawValue else { return }
        if handed[id] == nil { handedOrder.append(id) }
        handed[id] = title
        guard handedOrder.count > Self.handedKept else { return }
        while handedOrder.count > Self.handedKept { handed[handedOrder.removeFirst()] = nil }
        // In the same call as the removals: their readers re-run after it and find no slot, so they observe the key set.
        let kept = Set(handedOrder)
        handed.compact(keeping: kept.contains)
    }

    /// The title a start whose first prompt is `task` reads as: the prompt's naming line, as acpmux titles a chat by it.
    public nonisolated static func title(task: String) -> String? {
        AgentTurnStates.promptGist(task).flatMap { $0.isEmpty ? nil : $0 }
    }
}
