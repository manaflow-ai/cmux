import Foundation

extension AgentReplyPullRequests {
    /// The last rate limit GitHub reported, and what it allows.
    ///
    /// The GraphQL limit is points per hour (5,000 for a user), shared with everything else the
    /// user runs against GitHub: their own `gh`, scripts, agents. The cache is a background reader
    /// and must give way first. Under ``softFloor(_:)`` (a tenth of the limit, at least 500 points)
    /// it stops prefetching (``register(_:)`` and the ride-along of a probe), so only a card the
    /// person opens reads, and at most once per its freshness. Under ``hardFloor`` it reads nothing
    /// and serves its cache until `resetAt`, leaving the last points to the user's own work. A
    /// limit past its `resetAt` says nothing: the points have refilled.
    nonisolated struct Budget: Equatable, Sendable {
        static let hardFloor = 100

        var last: AgentChatPullRequestReader.RateLimit?

        static func softFloor(_ limit: Int) -> Int { max(limit / 10, 500) }

        /// Whether a read may run at `date`: a `background` one (a prefetch), or a card's own.
        func allows(background: Bool, at date: Date) -> Bool {
            guard let last, date < last.resetAt else { return true }
            if last.remaining < Self.hardFloor { return false }
            return !background || last.remaining >= Self.softFloor(last.limit)
        }
    }
}
