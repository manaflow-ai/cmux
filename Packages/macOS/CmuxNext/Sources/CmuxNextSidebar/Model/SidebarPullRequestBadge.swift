public import Foundation

/// A workspace row's pull requests in the session tree (`sidebar.sessionTree`, Claude desktop's
/// Code tab): how many, and the one color that says where they stand.
public nonisolated struct SidebarPullRequestBadge: Hashable, Sendable {
    public nonisolated enum Status: Int, Hashable, Sendable, Comparable {
        /// Every one merged: purple.
        case merged
        /// Open, and its checks pass or still run: green.
        case passing
        /// A draft or a conflict: orange.
        case attention
        /// A failed check: red. It wins over the others.
        case failing

        public static func < (lhs: Status, rhs: Status) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    public var count: Int
    public var status: Status
    /// Each pull request, newest first, for the badge's hover card (`SidebarPullRequestCard`);
    /// closed ones too, though the count and color leave them out.
    public var items: [SidebarPullRequestItem]

    public init(count: Int, status: Status, items: [SidebarPullRequestItem] = []) {
        self.count = count
        self.status = status
        self.items = items
    }

    /// One badge for several pull requests: their count, in the most urgent one's color.
    public static func combining(_ statuses: [Status]) -> SidebarPullRequestBadge? {
        guard let worst = statuses.max() else { return nil }
        return SidebarPullRequestBadge(count: statuses.count, status: worst)
    }

    /// One badge for `items`: the open and merged ones' count and most urgent color, and every
    /// item newest first; nil when none is open or merged and the card would be empty.
    public static func combining(items: [SidebarPullRequestItem]) -> SidebarPullRequestBadge? {
        guard var badge = combining(items.compactMap(\.state.badgeStatus)) else { return nil }
        badge.items = items.sorted { ($0.createdAt, $0.number, $0.url) > ($1.createdAt, $1.number, $1.url) }
        return badge
    }
}

/// One pull request in the badge's hover card: its title, where it stands, where it lives and its
/// size. The card lists them newest first; a click opens `url`. Codable for the native gallery's
/// fixtures (`sidebar.pull-request-card`).
public nonisolated struct SidebarPullRequestItem: Hashable, Sendable, Codable {
    /// Where it stands, as the card's pill says it.
    public nonisolated enum State: String, Hashable, Sendable, CaseIterable, Codable {
        case conflict, failing, passing, draft, merged, closed

        /// Its part in the row's badge; nil for a closed one, which the badge leaves out.
        public var badgeStatus: SidebarPullRequestBadge.Status? {
            switch self {
            case .conflict, .draft: .attention
            case .failing: .failing
            case .passing: .passing
            case .merged: .merged
            case .closed: nil
            }
        }
    }

    /// Always https.
    public var url: String
    /// `owner/repo`.
    public var repository: String
    public var number: Int
    public var title: String
    public var state: State
    public var additions: Int
    public var deletions: Int
    /// GitHub's ISO 8601 text, which sorts by time; empty when unknown.
    public var createdAt: String

    public init(url: String, repository: String, number: Int, title: String, state: State, additions: Int = 0,
                deletions: Int = 0, createdAt: String = "") {
        self.url = url
        self.repository = repository
        self.number = number
        self.title = title
        self.state = state
        self.additions = additions
        self.deletions = deletions
        self.createdAt = createdAt
    }

    /// A pull request page the card may open: `https://github.com/<owner>/<repo>/pull/<n>`, or the
    /// same on `enterpriseHost` (the user's `GH_HOST`). Anything else the summary carried (a peer's,
    /// a harness's) is never opened.
    public func isOpenable(enterpriseHost: String? = ProcessInfo.processInfo.environment["GH_HOST"]) -> Bool {
        RustSessionTree.call(.init(op: "openable", url: url, enterpriseHost: enterpriseHost))?.openable ?? false
    }

    /// `owner/repo` of a `https://<host>/owner/repo/pull/N` URL; empty for another.
    public static func repository(of url: String) -> String {
        RustSessionTree.call(.init(op: "repository", url: url))?.repository ?? ""
    }
}
