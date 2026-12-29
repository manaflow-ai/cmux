import CmuxNextWakeups
public import Foundation
public import Observation

/// The chat header's pull request chip, per chat (cx-tcwj): the header state reads ``badge(cwd:)`` while its watch observes
/// it, so the answer is pushed to the page when it lands. A folder is asked when the header first names it, then on the
/// header's own events: a page read after `freshness` (``askIfStale()``), a turn's end (``askAgain()``), and after
/// `freshness` while its checks run, so the dot turns when they finish. A wake of the watch asks nothing; nothing polls.
@MainActor @Observable
public final class AgentChatPullRequest {
    private struct Answer {
        var cwd: String
        var badge: AgentPanePullRequest?
        var at: ContinuousClock.Instant
    }

    private var answer: Answer?
    @ObservationIgnored private let reader: AgentChatPullRequestReader
    @ObservationIgnored private let freshness: Duration
    /// The folder being asked now.
    @ObservationIgnored private var asking: String?
    /// A turn ended while that ask ran: its answer may predate the agent's push, so ask once more.
    @ObservationIgnored private var askAfter = false
    /// Asks again while the answer's checks run.
    @ObservationIgnored private let refresh = DemandTimer(owner: "header-pull-request-checks")

    public init(reader: AgentChatPullRequestReader = AgentChatPullRequestReader(), freshness: Duration = .seconds(60)) {
        self.reader = reader
        self.freshness = freshness
    }

    @ObservationIgnored private var named: String? // the folder the header named last
    /// The pull request of `cwd`'s branch as last read (nil: none, or not read yet); asks only for a folder with no answer
    /// yet. It runs in the header's tracked read: a stale answer is asked again by ``askIfStale()``, never by a wake.
    public func badge(cwd: String?) -> AgentPanePullRequest? {
        named = cwd
        guard let cwd else { return nil }
        let known = answer?.cwd == cwd ? answer : nil
        if known == nil, asking != cwd { ask(cwd) }
        return known?.badge
    }

    /// The page read the header: asks again for its folder when the answer is older than `freshness`.
    public func askIfStale() {
        guard let cwd = named, asking != cwd, let known = answer, known.cwd == cwd, ContinuousClock.now - known.at > freshness else { return }
        ask(cwd)
    }

    /// Asks again for the folder last asked about, fresh or not: a turn ended, and the agent may
    /// have created the pull request or pushed to it (cx-mb1e0).
    public func askAgain() {
        if asking != nil { askAfter = true } else if let cwd = answer?.cwd { ask(cwd) }
    }

    private func ask(_ cwd: String) {
        asking = cwd
        refresh.cancel()
        let reader = reader
        // task-owner: one gh read per stale folder; its answer lands on this chat's state.
        Task { [weak self] in
            let badge = await reader.read(in: cwd)
            guard let self, asking == cwd else { return }
            asking = nil
            answer = Answer(cwd: cwd, badge: badge, at: .now)
            if askAfter {
                askAfter = false
                return ask(cwd)
            }
            guard badge?.checks.state == "pending" else { return }
            refresh.schedule(after: freshness) { @MainActor [weak self] in
                guard let self, answer?.cwd == cwd, asking == nil else { return }
                ask(cwd)
            }
        }
    }
}
