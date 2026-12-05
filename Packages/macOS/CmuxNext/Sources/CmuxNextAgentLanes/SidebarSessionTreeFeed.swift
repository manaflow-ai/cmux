public import CmuxNextAgentActivity
public import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextCompat
public import CmuxNextDaemon
import CmuxNextDesign
public import CmuxNextSidebar
import CmuxNextWakeups
import Foundation
import Observation

/// Feeds the sidebar's session tree (`sidebar.sessionTree`, Claude desktop's Code tab) from data the app already
/// has: each workspace's agent chats (their acpmux sessions), acpmux's `spawnedBy` on those sessions' lanes, the
/// parents another machine's daemon listed for the chats a chat there started (``RemoteAgentSessionLinks``, a Cloud
/// VM chat's children), the parent this Mac recorded when an agent opened a session's workspace
/// (``AgentSessionParents``, for a daemon that lists none), the pull request of each session folder's branch
/// (`gh pr view`, as the chat header's chip reads it) and each pull request a session opened (acpmux
/// `pullRequests`, `gh pr view <url>`). Off, it leaves `SidebarSessionTree.state` nil. The pull request reads also
/// run while only the Priority view is on (`sidebar.priorityView.enabled`), for its Red CI (``checksFailing(_:)``);
/// the tree then stays off.
@MainActor
public final class SidebarSessionTreeFeed {
    public static let shared = SidebarSessionTreeFeed()

    public let recordedParents: AgentSessionParents

    public init(recordedParents: AgentSessionParents? = nil) {
        self.recordedParents = recordedParents ?? AgentSessionParents(defaults: .standard)
    }

    private var task: Task<Void, Never>?
    /// Follows the workspace list (which workspaces, never their fields) while the pass runs.
    private var listTask: Task<Void, Never>?
    /// One observation per workspace of its agent chats (main-thread-scheduling.md section 3, O2): a tab change
    /// re-reads that workspace's tabs only, never every workspace's.
    private var observed: ObservedItems<WorkspaceModel, WorkspaceChats>?
    /// The workspaces `start` lists now, in order.
    private var listed: [WorkspaceModel] = []
    /// Each listed workspace's agent chats, joined: what the pass and ``workspaces(showing:)`` read.
    private let joined = JoinedChats()
    private var localHost: String?
    /// Also read by ``checksFailing(_:)``, the Priority view's Red CI.
    let pullRequests = SidebarPullRequestStore()

    /// What one pass reads: the tree, and the folders and pull request URLs it shows.
    nonisolated struct Pass: Equatable, Sendable {
        var state: SidebarSessionTreeState
        var asks: Set<String>
        /// The session tree (`sidebar.sessionTree`) is on, or some session has a parent (an agent started it: it
        /// nests or hides, `sidebar.showAgentSessions`): the pass writes `SidebarSessionTree.state`.
        var showsTree = true
        /// The pull request reads run (the tree, the Priority view or a row's badge wants them). Nesting alone asks
        /// GitHub nothing.
        var readsPullRequests = true
        /// acpmux's lanes were live (`AgentLaneStore.live`): the parents are this run's own, not the saved ones held.
        var lanesLive = true
    }

    /// No acpmux here (no lanes will come to replace the lineage the last run saved): the tree draws none of it.
    public func dropSavedLineage(tree: SidebarSessionTree = .shared) { tree.dropSavedLineage() }

    /// One workspace's agent chat tabs, in model order (its name only for the DEBUG pull request fixture).
    nonisolated struct WorkspaceChats: Equatable, Sendable {
        var id: SidebarWorkspaceID
        var refs: [AgentSessionRef]
        var name: String?
    }

    /// The joined chats of every listed workspace; nil while the pass does not run (setting off).
    @Observable @MainActor final class JoinedChats {
        var chats: [WorkspaceChats]?
    }

    /// Follows the setting, the lanes and every machine's `workspaces` from now on. `localHost` is
    /// this Mac's `install:<id>`: the lanes are this Mac's acpmux sessions. The workspace list is observed
    /// without reading any workspace's fields, and each workspace's chats are their own observation, so one
    /// tab's change re-reads its workspace only and the pass reads the joined chats, never a tab.
    public func start(workspaces: @escaping @MainActor @Sendable () -> [WorkspaceModel], localHost: String?,
                      lanes: AgentLaneStore = .shared, remote: RemoteAgentSessionLinks = .shared,
                      recorded: AgentSessionParents? = nil, tree: SidebarSessionTree = .shared) {
        guard task == nil else { return }
        self.localHost = localHost
        let storedParents = recorded ?? self.recordedParents
        let pullRequests = pullRequests
        let fixture = SidebarPullRequestFixture.enabled
        let joined = joined
        observed = ObservedItems(item: { workspace in Self.chats(of: workspace, named: fixture) }, same: { $0 == $1 },
                                 changed: { [weak self] in self?.settle() })
        // task-owner: the app (one feed for the app's life); event-driven (Observation)
        listTask = Task { [weak self] in
            for await trigger in ObservationStream({ () -> ObservationTrigger<[WorkspaceModel]?> in
                // The lineage always runs: it nests agent-started sessions (`sidebar.showAgentSessions` on) or hides them.
                ObservationTrigger(workspaces())
            }) {
                guard let self else { return }
                guard let models = trigger.value else {
                    observed?.cancelAll()
                    listed = []
                    if joined.chats != nil { joined.chats = nil }
                    continue
                }
                listed = models
                settle()
            }
        }
        // task-owner: the app (one feed for the app's life); event-driven (Observation)
        task = Task {
            for await pass in ObservationStream({ () -> Pass? in
                let sections = DesignSettings.shared.sidebarSections
                // Lineage always: agent-started sessions nest (`sidebar.showAgentSessions` on) or hide (off, the default).
                let reads = Self.readsPullRequests(sections) || Self.readsBadges(sections), nests = true
                // Until acpmux's watch delivers its page (a launch, a gap) the lanes hold no `spawnedBy`: the lineage
                // drawn last stands in, so no row un-nests now and nests again when the lanes land.
                let lanesLive = lanes.live, held = lanesLive || !nests ? [:] : tree.savedParents
                guard let listed = joined.chats else {
                    guard !held.isEmpty else { return nil }
                    var pass = Self.shaped(Pass(state: SidebarSessionTreeState(parents: held), asks: []),
                                           sessionTree: sections.sessionTree, nests: nests, reads: false)
                    pass.lanesLive = false
                    return pass
                }
                // Each local session's links only (`AgentLaneStore.links(_:)`): an agent's new step or state passes nothing
                // again; with the badges on this pass ran over every workspace on every agent event.
                let chats = listed.map { ($0.id, $0.refs) }
                var links: [String: AgentLaneLinks] = [:]
                for (_, refs) in chats {
                    for ref in refs where ref.host == localHost {
                        if let session = ref.session, let link = lanes.links(session) { links[session] = link }
                    }
                }
                var pass = Self.pass(chats, links: links, remoteParentsByHost: remote.parentsByHost,
                                     hostAliases: remote.hostAliases, recordedParents: storedParents.parents,
                                     localHost: localHost, pullRequests: reads ? pullRequests.answers : [:])
                pass.state.parents = Self.holding(pass.state.parents, saved: held)
                pass.lanesLive = lanesLive
                pass = Self.shaped(pass, sessionTree: sections.sessionTree, nests: nests, reads: reads)
                // Captures: sample pull requests on every row, and no GitHub reads.
                if fixture, pass.readsPullRequests {
                    (pass.state.pullRequests, pass.asks) = (SidebarPullRequestFixture.badges(listed.map { (id: $0.id, name: $0.name ?? "") }), [])
                }
                return pass
            }) {
                Self.publish(pass, to: tree)
                // The lanes' own lineage is the one to keep: a later launch or gap holds it.
                if let pass, pass.lanesLive { tree.savedParents = pass.state.parents }
                if let pass, pass.readsPullRequests, !fixture { pullRequests.refresh(pass.asks) } else { pullRequests.stop() }
            }
        }
    }

    /// `parents` while acpmux's lanes are not live: the `saved` lineage (the one drawn last while they were) wins, and a
    /// parent the pass found for a row the saved lineage leaves loose (a parent recorded since) is added where it
    /// closes no loop. With nothing saved, `parents` as they are.
    static func holding(_ parents: [SidebarWorkspaceID: SidebarWorkspaceID],
                        saved: [SidebarWorkspaceID: SidebarWorkspaceID]) -> [SidebarWorkspaceID: SidebarWorkspaceID] {
        guard !saved.isEmpty else { return parents }
        var forest = ParentForest()
        for (child, parent) in saved.sorted(by: { $0.key.rawValue < $1.key.rawValue })
            where forest.canSetParent(parent, for: child) { forest.setParent(parent, for: child) }
        for (child, parent) in parents.sorted(by: { $0.key.rawValue < $1.key.rawValue })
            where forest.parents[child] == nil && forest.canSetParent(parent, for: child) { forest.setParent(parent, for: child) }
        return forest.parents
    }

    /// `pass` as the settings shape it: the tree shows while `sidebar.sessionTree` is on, or while lineage nesting is
    /// on and some workspace has a parent; it nests only while nesting is on (off, every workspace is top level), and
    /// GitHub is asked only when `reads`. Nesting with no lineage shows no tree, so the list lays out exactly as with
    /// nesting off: the layouts that stand aside for the tree (Projects and Recents, the Settled fold, the one-row
    /// insert) keep working until an agent starts a session.
    static func shaped(_ pass: Pass, sessionTree: Bool, nests: Bool, reads: Bool) -> Pass {
        var pass = pass
        (pass.showsTree, pass.readsPullRequests) = (sessionTree || (nests && !pass.state.parents.isEmpty), reads)
        if !nests { pass.state.parents = [:] }
        return pass
    }

    /// The listed workspaces' chats now: only workspaces new to the list are read (their own observations
    /// keep the rest); the joined list is written only when it changed.
    private func settle() {
        guard let observed else { return }
        let chats = observed.items(for: listed, id: { "\(ObjectIdentifier($0))" })
        if joined.chats != chats { joined.chats = chats }
    }

    /// The workspaces whose agent tab shows one of `sessions` (this Mac's acpmux sessions), with that
    /// session: the Needs You tray's answerable items (``SidebarApprovals``). It reads the joined chats
    /// (none while the pass does not run: the tray is the session tree's), never a tab; none while
    /// `sessions` is empty; nil host (before `start`, no install id) finds none.
    func workspaces(showing sessions: Set<String>) -> [SidebarWorkspaceID: String] {
        guard !sessions.isEmpty, let localHost, let chats = joined.chats else { return [:] }
        return Self.workspaces(showing: sessions, in: chats.map { ($0.id, $0.refs) }, localHost: localHost)
    }

    /// ``workspaces(showing:)`` over each workspace's agent chats: a tab of another machine never
    /// matches, whatever its session id.
    static func workspaces(showing sessions: Set<String>, in chats: [(SidebarWorkspaceID, [AgentSessionRef])],
                           localHost: String) -> [SidebarWorkspaceID: String] {
        var found: [SidebarWorkspaceID: String] = [:]
        for (id, refs) in chats {
            if let session = refs.lazy.compactMap({ $0.host == localHost ? $0.session : nil }).first(where: sessions.contains) {
                found[id] = session
            }
        }
        return found
    }

    /// `pass` into `tree`: the badges whenever the feed runs, the tree itself only while it shows.
    static func publish(_ pass: Pass?, to tree: SidebarSessionTree) {
        let state = tree.pinningFixture(pass?.showsTree == true ? pass?.state : nil)
        if tree.state != state { tree.state = state }
        let badges = pass?.state.pullRequests ?? [:]
        if tree.pullRequests != badges { tree.pullRequests = badges }
    }

    /// Each workspace's agent chat tabs, in model order.
    static func chats(_ workspaces: [WorkspaceModel]) -> [(SidebarWorkspaceID, [AgentSessionRef])] {
        workspaces.map { workspace in
            let chats = chats(of: workspace, named: false)
            return (chats.id, chats.refs)
        }
    }

    /// One workspace's agent chat tabs, in model order; with its name when `named` (the DEBUG fixture's badges).
    static func chats(of workspace: WorkspaceModel, named: Bool) -> WorkspaceChats {
        WorkspaceChats(id: SidebarWorkspaceID(workspace.id),
                       refs: workspace.screens.flatMap(\.panes).flatMap(\.tabs).compactMap(\.agentSession),
                       name: named ? workspace.name : nil)
    }

    static func pass(_ chats: [(SidebarWorkspaceID, [AgentSessionRef])], lanes: [String: AgentActivityLane],
                     remoteParentsByHost: [String: [String: String]] = [:], hostAliases: [String: Set<String>] = [:],
                     recordedParents: [AgentSessionParents.Identity: AgentSessionParents.Identity] = [:], localHost: String?,
                     pullRequests: [String: AgentPanePullRequest]) -> Pass {
        pass(chats, links: lanes.mapValues(AgentLaneLinks.init),
             remoteParentsByHost: remoteParentsByHost, hostAliases: hostAliases, recordedParents: recordedParents,
             localHost: localHost, pullRequests: pullRequests)
    }

    /// The pass over each session's links (`AgentLaneLinks`): all it reads of a lane.
    static func pass(_ chats: [(SidebarWorkspaceID, [AgentSessionRef])], links lanes: [String: AgentLaneLinks],
                     remoteParentsByHost: [String: [String: String]] = [:], hostAliases: [String: Set<String>] = [:],
                     recordedParents: [AgentSessionParents.Identity: AgentSessionParents.Identity] = [:],
                     localHost: String?, pullRequests: [String: AgentPanePullRequest]) -> Pass {
        // Each workspace's acpmux sessions on this Mac (the lanes cover this Mac's acpmux only), and
        // its chats on other machines whose parent that machine's daemon listed. Session ids are
        // scoped to a daemon, so every owner lookup keeps the tab's host alongside its id.
        var sessions: [SidebarWorkspaceID: [AgentSessionRef]] = [:]
        var remote: [SidebarWorkspaceID: [AgentSessionRef]] = [:]
        var owner: [AgentSessionParents.Identity: SidebarWorkspaceID] = [:]
        for (id, refs) in chats {
            for ref in refs {
                guard let session = ref.session else { continue }
                let identity = AgentSessionParents.identity(host: ref.host, session: session)
                if ref.host == localHost { sessions[id, default: []].append(ref) } else { remote[id, default: []].append(ref) }
                owner[identity] = owner[identity] ?? id
            }
        }
        // A daemon can key its tabs by more than one host (a tab's `install:<id>` and the daemon's store
        // `registry:<id>`, ``RemoteAgentSessionLinks/hostAliases``): a session is looked up under its own
        // host first, then under that daemon's other keys, so a child and its parent nest across them.
        func keys(_ host: String) -> [String] { [host] + (hostAliases[host] ?? []).sorted() }
        func owning(_ host: String, _ session: String) -> SidebarWorkspaceID? {
            for key in keys(host) {
                if let id = owner[AgentSessionParents.identity(host: key, session: session)] { return id }
            }
            return nil
        }
        /// The daemon's own links (under `host` or another of its keys); none until it reports. Never the
        /// hostless map (``RemoteAgentSessionLinks/parents``): every tab here has a host and every app
        /// wire notes under it (``AgentTabRemoteHost``), so that map holds only a hostless route's links,
        /// which no tab's host can claim without borrowing another daemon's reused session ids.
        func daemonLinks(_ host: String) -> [String: String] {
            for key in keys(host) {
                if let links = remoteParentsByHost[key] { return links }
            }
            return [:]
        }
        func recordedParent(_ host: String, _ session: String) -> AgentSessionParents.Identity? {
            for key in keys(host) {
                if let parent = recordedParents[AgentSessionParents.identity(host: key, session: session)] { return parent }
            }
            return nil
        }
        var state = SidebarSessionTreeState()
        var agentStates: [SidebarWorkspaceID: SidebarAgentState] = [:]
        var asks: Set<String> = []
        // Even daemon-provided lineage can be cyclic after a corrupted replay or two peers
        // reporting each other as parent. Keep the same cycle guard as recorded fallbacks:
        // the sidebar needs a forest, and a bad edge must never hide either chat.
        var forest = ParentForest()
        for (id, refs) in remote {
            if let parent = refs.lazy.compactMap({ child -> SidebarWorkspaceID? in
                guard let session = child.session,
                      let parentID = daemonLinks(child.host)[session] else { return nil }
                return owning(child.host, parentID)
            }).first(where: { forest.canSetParent($0, for: id) }) {
                forest.setParent(parent, for: id)
            }
        }
        for (id, refs) in sessions {
            let shown = refs.compactMap { $0.session.flatMap { lanes[$0] } }
            if let parent = shown.lazy.compactMap({ lane -> SidebarWorkspaceID? in
                guard let parentID = lane.spawnedBy, let localHost else { return nil }
                return owner[AgentSessionParents.identity(host: localHost, session: parentID)]
            }).first(where: { forest.canSetParent($0, for: id) }) {
                forest.setParent(parent, for: id)
            }
            // The strongest of its agents' states: one waiting on you outranks one still running.
            if let state = shown.map({ Self.state($0.state) }).max() { agentStates[id] = state }
            let wanted = Self.asks(links: shown)
            asks.formUnion(wanted)
            state.pullRequests[id] = Self.badge(wanted, answers: pullRequests)
        }
        state.states = agentStates
        // The parent recorded when an agent opened the workspace, only for a session whose daemon lists no
        // lineage at all: a daemon parent wins even when no workspace here shows it. Applied last, to the
        // workspaces the daemons left without a parent, and never where it would close a loop.
        for (id, refs) in chats where forest.parents[id] == nil {
            let recorded = refs.lazy.compactMap { ref -> SidebarWorkspaceID? in
                guard let session = ref.session else { return nil }
                let daemon = ref.host == localHost ? lanes[session]?.spawnedBy
                    : daemonLinks(ref.host)[session]
                guard daemon == nil else { return nil }
                return recordedParent(ref.host, session).flatMap { parent in parent.session.flatMap { owning(parent.host, $0) } }
            }
            if let parent = recorded.first(where: { forest.canSetParent($0, for: id) }) {
                forest.setParent(parent, for: id)
            }
        }
        state.parents = forest.parents
        return Pass(state: state, asks: asks)
    }

    /// Maintains a directed forest (`child -> parent`) with path-compressed root lookups so
    /// cycle checks on unparented nodes stay amortized near O(1) instead of walking O(N) chains.
    private struct ParentForest {
        var parents: [SidebarWorkspaceID: SidebarWorkspaceID] = [:]
        private var roots: [SidebarWorkspaceID: SidebarWorkspaceID] = [:]

        mutating func root(of node: SidebarWorkspaceID) -> SidebarWorkspaceID {
            var current = node
            var trail: [SidebarWorkspaceID] = []
            while let next = roots[current] ?? parents[current], next != current {
                trail.append(current)
                current = next
            }
            for visited in trail { roots[visited] = current }
            return current
        }

        mutating func canSetParent(_ parent: SidebarWorkspaceID, for child: SidebarWorkspaceID) -> Bool {
            guard parent != child else { return false }
            if parents[child] == nil {
                return root(of: parent) != child
            }
            return !SidebarSessionTreeFeed.reaches(from: parent, to: child, in: parents)
        }

        mutating func setParent(_ parent: SidebarWorkspaceID, for child: SidebarWorkspaceID) {
            if let old = parents.updateValue(parent, forKey: child) {
                if old != parent { roots.removeAll(keepingCapacity: true) }
            } else {
                roots[child] = root(of: parent)
            }
        }
    }

    /// True when following `parents` up from `start` reaches `target` (a new edge target -> start would loop).
    static func reaches(from start: SidebarWorkspaceID, to target: SidebarWorkspaceID,
                        in parents: [SidebarWorkspaceID: SidebarWorkspaceID]) -> Bool {
        var seen: Set<SidebarWorkspaceID> = []
        var next: SidebarWorkspaceID? = start
        while let node = next, seen.insert(node).inserted {
            if node == target { return true }
            next = parents[node]
        }
        return false
    }

    /// What a workspace's sessions show: their folders (each one's branch's pull request) and the
    /// pull requests they opened (their URLs), as ``SidebarPullRequestStore`` keys them.
    static func asks(_ lanes: [AgentActivityLane]) -> [String] { asks(links: lanes.map(AgentLaneLinks.init)) }

    static func asks(links lanes: [AgentLaneLinks]) -> [String] {
        let folders = Set(lanes.compactMap(\.cwd)).sorted()
        var opened: [String] = []
        for url in lanes.flatMap(\.pullRequests) where !opened.contains(url) { opened.append(url) }
        return folders + opened
    }

    /// The badge of `asks`' answers, with each one's line for the hover card: each pull request
    /// once, though a folder's branch's and an opened one's URL, or two sessions in one folder,
    /// name the same.
    static func badge(_ asks: [String], answers: [String: AgentPanePullRequest]) -> SidebarPullRequestBadge? {
        var seen: Set<String> = []
        let items = asks.compactMap { answers[$0] }.filter { seen.insert($0.url).inserted }.map(Self.item)
        return SidebarPullRequestBadge.combining(items: items)
    }

    /// A lane's state in the tree's terms: acpmux's `input` waits on the person; a lost agent counts as failed.
    static func state(_ lane: AgentActivityLane.State) -> SidebarAgentState {
        switch lane {
        case .input: .blocked
        case .failed, .lost: .failed
        case .working: .running
        case .idle: .idle
        }
    }

    /// The badge color of one pull request; nil for a closed one, which the badge leaves out.
    static func status(_ pullRequest: AgentPanePullRequest) -> SidebarPullRequestBadge.Status? {
        item(pullRequest).state.badgeStatus
    }

    /// One pull request's line in the hover card. Failed checks say so before a conflict (red wins
    /// over orange); a pending check reads as passing until it fails.
    static func item(_ pullRequest: AgentPanePullRequest) -> SidebarPullRequestItem {
        let state: SidebarPullRequestItem.State = switch pullRequest.state {
        case "merged": .merged
        case "closed": .closed
        case "draft": .draft
        default: pullRequest.checks.state == "failing" ? .failing : pullRequest.mergeable == "conflicting" ? .conflict : .passing
        }
        return SidebarPullRequestItem(url: pullRequest.url, repository: SidebarPullRequestItem.repository(of: pullRequest.url),
                                      number: pullRequest.number, title: pullRequest.title, state: state,
                                      additions: pullRequest.additions, deletions: pullRequest.deletions,
                                      createdAt: pullRequest.createdAt)
    }
}

/// The pull request of each session folder's branch and of each pull request URL a session opened,
/// for the sidebar's session tree: read with the chat header's reader (two gh calls at a time, never
/// prompting), at most once every five minutes per folder or URL: when the tree passes again (a
/// lane or a workspace changed), and once every five minutes on its own while the tree shows
/// open pull requests (an idle session's CI can still fail). Every stale folder goes in one batched
/// read (`read(folders:)`: local git finds its branch, then two GraphQL calls per 50 folders), and
/// every stale github.com URL in one batched GraphQL read (`read(urls:)`), never one call per folder
/// or pull request; a failed read keeps the last answers. The
/// chat header's chip shares those two calls, so the sidebar asks seldom and never stalls it.
@MainActor @Observable
final class SidebarPullRequestStore {
    /// By folder or URL; a folder whose branch has no pull request has none.
    private(set) var answers: [String: AgentPanePullRequest] = [:]
    @ObservationIgnored private var asked: [String: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var asking: Set<String> = []
    /// Failed reads in a row, by URL: each doubles its wait, up to ``maximumBackoff``.
    @ObservationIgnored private var failures: [String: Int] = [:]
    /// The most doublings of `freshness` a failing URL waits (5 minutes become 80).
    static let maximumBackoff = 4
    @ObservationIgnored private let reader: AgentChatPullRequestReader
    /// What the tree showed last, read again by ``recheck``.
    @ObservationIgnored private var shown: Set<String> = []
    /// Reads `shown` again once `freshness` passes, though nothing in the tree changed.
    @ObservationIgnored private let recheck = DemandTimer(owner: "sidebar.pullRequests.recheck")
    @ObservationIgnored private let freshness: Duration

    init(reader: AgentChatPullRequestReader = AgentChatPullRequestReader(), freshness: Duration = .seconds(300)) {
        self.reader = reader
        self.freshness = freshness
    }

    /// Asks again for each of `asks` (a folder, or a pull request's `https://` URL) whose answer is
    /// missing or older than `freshness`.
    func refresh(_ asks: Set<String>) {
        refresh(asks, onlyInFlight: false)
    }

    /// `onlyInFlight` is the recheck: it reads again only the open or draft pull requests, since a
    /// folder without one or a merged or closed one changes only with a lane or a workspace.
    private func refresh(_ asks: Set<String>, onlyInFlight: Bool) {
        shown = asks
        // Drop what the tree no longer shows (closed workspaces, ended sessions).
        let kept = asks.union(asking)
        let pruned = answers.filter { kept.contains($0.key) }
        if pruned.count != answers.count { answers = pruned } // a set always notifies the tree's observation
        asked = asked.filter { kept.contains($0.key) }
        failures = failures.filter { kept.contains($0.key) }
        scheduleRecheck()
        let stale = asks.filter { key in
            !asking.contains(key) && !isSettled(key) && (!onlyInFlight || inFlight(key)) && asked[key].map { ContinuousClock.now - $0 >= wait(key) } ?? true
        }
        let urls = stale.filter { $0.hasPrefix("https://") }.sorted()
        let folders = stale.subtracting(urls).sorted()
        // Folders all go stale together every five minutes: one batched read for them, never one
        // `gh pr view` each (40 lanes were a 40-call burst on the user's GitHub login each recheck).
        if !folders.isEmpty { ask(folders, fetch: { reader, keys in await reader.read(folders: keys) }) }
        if !urls.isEmpty { ask(urls, fetch: { reader, keys in await reader.read(urls: keys) }) }
    }

    private func ask(_ keys: [String],
                     fetch: @escaping @Sendable (AgentChatPullRequestReader, [String]) async -> [String: AgentPanePullRequest?]) {
        asking.formUnion(keys)
        for key in keys { asked[key] = .now }
        let reader = reader
        // task-owner: one batched gh read for every stale folder or URL; the answers land in `answers`.
        Task { [weak self] in
            let read = await fetch(reader, keys)
            guard let self else { return }
            asking.subtract(keys)
            // A folder or URL whose read failed keeps its last answer and waits longer; one GitHub has
            // no pull request for clears.
            for key in keys {
                guard let answer = read[key] else {
                    failures[key, default: 0] += 1
                    continue
                }
                failures[key] = nil
                if answers[key] != answer { answers[key] = answer }
            }
            scheduleRecheck()
        }
    }

    /// Keeps the recheck pending while the tree shows an open or draft pull request, else stops it.
    /// It runs on every refresh and again when an answer lands: the first answer is what makes a
    /// shown pull request open, and the store reads it again then without waiting for the tree.
    private func scheduleRecheck() {
        if freshness > .zero, shown.contains(where: inFlight) {
            recheck.scheduleIfIdle(after: freshness) { @MainActor [weak self] in
                guard let self else { return }
                refresh(shown, onlyInFlight: true)
            }
        } else {
            recheck.cancel()
        }
    }

    /// Whether the five-minute recheck is pending.
    var rechecks: Bool { recheck.isScheduled }

    /// Stops the recheck: the tree is off.
    func stop() {
        shown = []
        recheck.cancel()
    }

    /// A merged pull request's URL: it never changes again, so it is not asked again. (A closed one
    /// can be reopened; a folder's branch can get a new pull request after one merges, so both are.)
    func isSettled(_ key: String) -> Bool {
        key.hasPrefix("https://") && answers[key]?.state == "merged"
    }

    /// A shown pull request whose CI or review can still change on its own (open or draft): what
    /// keeps the five-minute recheck. A folder without one, or a merged or closed one, changes only
    /// with a lane or a workspace, which passes the tree again anyway.
    func inFlight(_ key: String) -> Bool {
        guard let state = answers[key]?.state else { return false }
        return state != "merged" && state != "closed"
    }

    /// How long `key`'s answer stays fresh: `freshness`, doubled for each failed read in a row.
    func wait(_ key: String) -> Duration {
        freshness * (1 << min(failures[key] ?? 0, Self.maximumBackoff))
    }
}
