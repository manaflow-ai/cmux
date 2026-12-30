public import Foundation

/// "What's in this build": the pull requests merged after the build this Mac runs, up to the
/// offered (or running) one, grouped by area (Leo 2026-11-26: "hm do we display which prs go into
/// which nightly maybe that'd be useful per thing?"). Each build's notes list the changes since the
/// previous build that published notes, so a span is the union of every build's notes in it.
nonisolated public struct BuildPullRequests: Codable, Equatable, Sendable {
    public struct Item: Codable, Equatable, Sendable {
        public var pr: Int
        public var title: String
        public var author: String?
        public var url: URL
        /// The build whose notes list it (the newest one when several do).
        public var build: String

        public init(pr: Int, title: String, author: String?, url: URL, build: String) {
            self.pr = pr
            self.title = title
            self.author = author
            self.url = url
            self.build = build
        }
    }

    public struct Group: Codable, Equatable, Sendable {
        /// The area's name; nil is "Other" (notes without an area).
        public var area: String?
        public var items: [Item]

        public init(area: String?, items: [Item]) {
            self.area = area
            self.items = items
        }
    }

    /// Areas in the order their first (newest) PR appears; "Other" last.
    public var groups: [Group]
    /// Internal (CI or tooling only) PRs, counted and not listed.
    public var internalCount: Int

    public var count: Int { groups.reduce(0) { $0 + $1.items.count } }
    public var isEmpty: Bool { groups.isEmpty }

    public init(groups: [Group], internalCount: Int = 0) {
        self.groups = groups
        self.internalCount = internalCount
    }
}
