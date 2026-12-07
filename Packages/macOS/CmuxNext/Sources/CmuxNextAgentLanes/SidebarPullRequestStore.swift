import CmuxNextAgentActivity
import CmuxNextAgentPane
import CmuxNextWakeups
import Foundation
import Observation

/// The pull request of each session folder's branch and of each pull request URL a session opened,
/// for the sidebar's session tree: read with the chat header's reader (two gh calls at a time, never
/// prompting), at most once every five minutes per folder or URL: when the tree passes again (a
/// lane or a workspace changed), and once every five minutes on its own while the tree shows
/// open pull requests (an idle session's CI can still fail). Every stale folder goes in one batched
/// read (`read(folders:)`: local git finds its branch, then two GraphQL calls per 50 folders), and
/// every stale github.com URL in one batched GraphQL read (`read(urls:)`), never one call per folder
/// or pull request; a failed read keeps the last answers. The
/// chat header's chip shares those two calls, so the sidebar asks seldom and never stalls it.
///
/// A sidebar row reads an answer through its chats' lanes (the Red CI of its chip,
/// ``SidebarSessionTreeFeed/checksFailing(_:)``), so each answer that changes names the sessions asking for it
/// (`AgentLaneStore.rowsChanged(asking:)`: the lanes know who asks, and name the workspaces showing them). The
/// rows' pull request badge is not read from here: the list draws it from `SidebarSessionTree.pullRequests`.
@MainActor @Observable
final class SidebarPullRequestStore {
    /// By folder or URL; a folder whose branch has no pull request has none. Written by ``write(_:)`` alone.
    private(set) var answers: [String: AgentPanePullRequest] = [:]
    /// The lanes whose sessions ask for the answers: they name the rows of a changed one.
    @ObservationIgnored private let lanes: AgentLaneStore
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

    init(reader: AgentChatPullRequestReader = AgentChatPullRequestReader(), freshness: Duration = .seconds(300),
         lanes: AgentLaneStore = .shared) {
        self.reader = reader
        self.freshness = freshness
        self.lanes = lanes
    }

    /// The one place the answers are written: each of `changes` becomes its key's answer (nil: it has none now).
    /// The keys whose answer is another one are stored in one write of the map, and the sessions asking for them
    /// are named; an answer read again unchanged (every recheck, mostly) writes and names nothing.
    private func write(_ changes: [String: AgentPanePullRequest?]) {
        let changed = changes.filter { answers[$0.key] != $0.value }
        guard !changed.isEmpty else { return }
        var next = answers
        for (key, answer) in changed { next[key] = answer }
        answers = next
        lanes.rowsChanged(asking: changed.keys)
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
        // Written only when some answer goes: a set always notifies the tree's observation.
        write(Dictionary(uniqueKeysWithValues: answers.keys.filter { !kept.contains($0) }.map { ($0, AgentPanePullRequest?.none) }))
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
            var landed: [String: AgentPanePullRequest?] = [:]
            // A folder or URL whose read failed keeps its last answer and waits longer; one GitHub has
            // no pull request for clears.
            for key in keys {
                guard let answer = read[key] else { failures[key, default: 0] += 1; continue }
                failures[key] = nil
                landed[key] = .some(answer)
            }
            write(landed)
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
