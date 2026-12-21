import Foundation

/// The workspace lists both benches load: the same rows on the Mac sidebar and the iPhone Workspaces list, old view
/// and Metal view, so every number compares like with like. Deterministic: a size and a seed give the same rows.
public struct ListFixture: Equatable, Sendable {
    public enum Status: String, Codable, Equatable, Sendable, CaseIterable {
        case idle, working, needsYou, failed, done
    }

    public struct Group: Equatable, Sendable {
        public var id: String
        public var name: String
        /// 0 ..< 8: the group's tint slot.
        public var tint: Int
        public var collapsed: Bool
    }

    public struct Workspace: Equatable, Sendable {
        public var id: String
        public var title: String
        /// The second line: a branch, a folder or the last agent line.
        public var detail: String
        /// Nil: loose (no group).
        public var groupID: String?
        public var pinned: Bool
        public var unread: Int
        public var status: Status
        /// SF Symbol the row shows.
        public var symbol: String
    }

    public var name: String
    public var groups: [Group]
    /// In list order: pinned first, then each group's members, then loose rows.
    public var workspaces: [Workspace]

    /// The sizes the benches run.
    public static let benchSizes = [50, 500, 5_000]

    /// `count` workspaces, `count / 10` groups (2 at least, 60 at most), 8 pinned, 1 in 10 unread, 1 in 20 working,
    /// 1 in 50 needing the person; titles of every length, a few with emoji and CJK (font fallback).
    public static func make(count: Int, seed: UInt64 = 1) -> ListFixture {
        var rng = SplitMix(seed: seed &+ UInt64(count))
        let groupCount = min(60, max(2, count / 10))
        let groups = (0..<groupCount).map { index in
            Group(id: "g\(index)", name: groupNames[index % groupNames.count] + (index >= groupNames.count ? " \(index / groupNames.count + 1)" : ""),
                  tint: index % 8, collapsed: index % 7 == 6)
        }
        var rows: [Workspace] = []
        rows.reserveCapacity(count)
        for index in 0..<count {
            let pinned = index < min(8, count / 4)
            let grouped = !pinned && index % 5 != 4
            let status: Status
            switch index {
            case _ where index % 50 == 7: status = .needsYou
            case _ where index % 20 == 3: status = .working
            case _ where index % 97 == 11: status = .failed
            case _ where index % 13 == 5: status = .done
            default: status = .idle
            }
            rows.append(Workspace(
                id: "ws\(index)",
                title: title(index, &rng),
                detail: details[Int(rng.next() % UInt64(details.count))],
                groupID: grouped ? groups[Int(rng.next() % UInt64(groupCount))].id : nil,
                pinned: pinned,
                unread: index % 10 == 1 ? Int(1 + rng.next() % 12) : 0,
                status: status,
                symbol: symbols[index % symbols.count]))
        }
        // List order: pins, then groups in order with their members, then loose rows.
        let pins = rows.filter(\.pinned)
        var byGroup: [String: [Workspace]] = [:]
        var loose: [Workspace] = []
        for row in rows where !row.pinned {
            if let group = row.groupID { byGroup[group, default: []].append(row) } else { loose.append(row) }
        }
        let ordered = pins + groups.flatMap { byGroup[$0.id] ?? [] } + loose
        return ListFixture(name: "n\(count)", groups: groups, workspaces: ordered)
    }

    /// Named fixtures: `n50`, `n500`, `n5000`, `empty`.
    public static func named(_ name: String) -> ListFixture? {
        if name == "empty" { return ListFixture(name: "empty", groups: [], workspaces: []) }
        guard name.hasPrefix("n"), let count = Int(name.dropFirst()), count >= 0 else { return nil }
        return make(count: count)
    }

    static let groupNames = ["cmux", "platform", "ios", "design", "infra", "docs", "chief", "browser", "fleet", "web",
                             "release", "agents"]
    static let symbols = ["terminal", "bubble.left", "globe", "doc.text", "folder", "hammer", "sparkles", "cpu"]
    static let details = ["main", "feat-cmux-next", "fix/sidebar-drag", "~/Development/cmux", "Running tests…",
                          "Waiting for your answer", "lane/metal-sidebar", "Updated 3 files", "origin/main · 2 ahead",
                          "Build succeeded", "Reading SidebarListView.swift", "worktrees/feat-cmux-next-x"]
    static let words = ["Fix", "sidebar", "drag", "reorder", "Metal", "transcript", "review", "PR", "build", "fleet",
                        "nightly", "iOS", "pairing", "glyph", "atlas", "spring", "scroll", "hitch", "workspace",
                        "groups", "pins", "badge", "unread", "rename", "context", "menu", "VoiceOver", "release"]
    static let flourishes = ["🚀", "✅", "修正", "ビルド", "🔥", "Ünïcödé", "→"]

    static func title(_ index: Int, _ rng: inout SplitMix) -> String {
        let length = 1 + Int(rng.next() % 9)
        var parts = (0..<length).map { _ in words[Int(rng.next() % UInt64(words.count))] }
        if index % 17 == 9 { parts.append(flourishes[index % flourishes.count]) }
        return parts.joined(separator: " ")
    }
}

/// The live updates both benches replay against a fixture: titles, statuses, unread counts and spinners change at a
/// steady rate across the whole list (on screen and off), as a busy person's agents make them.
public struct ListUpdateScript: Sendable {
    public enum Change: Equatable, Sendable {
        case title(id: String, String)
        case detail(id: String, String)
        case status(id: String, ListFixture.Status)
        case unread(id: String, Int)
    }

    private var rng: SplitMix
    private let ids: [String]

    public init(fixture: ListFixture, seed: UInt64 = 7) {
        rng = SplitMix(seed: seed)
        ids = fixture.workspaces.map(\.id)
    }

    /// One tick's changes: `perTick` rows, each one of the four kinds. The bench sends 30 ticks a second.
    public mutating func tick(_ index: Int, perTick: Int = 8) -> [Change] {
        guard !ids.isEmpty else { return [] }
        return (0..<perTick).map { offset in
            let id = ids[Int(rng.next() % UInt64(ids.count))]
            switch (index + offset) % 4 {
            case 0: return .title(id: id, ListFixture.title(index &+ offset, &rng))
            case 1: return .detail(id: id, ListFixture.details[Int(rng.next() % UInt64(ListFixture.details.count))])
            case 2: return .status(id: id, ListFixture.Status.allCases[Int(rng.next() % 5)])
            default: return .unread(id: id, Int(rng.next() % 15))
            }
        }
    }
}

/// SplitMix64: small, fast, and the same on every platform.
public struct SplitMix: Sendable {
    private var state: UInt64
    public init(seed: UInt64) { state = seed }
    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
