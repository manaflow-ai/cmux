import CmuxNextSettings
import Foundation
import Testing

/// RFD 0226 section 5, item 4: the sidebar's structural pass asks for each group's `workspaceGroups.byCwd`
/// entry on every pass. ``WorkspaceGroupConfig/EntryCache`` runs the rule match once per distinct anchor
/// folder per config, so the match count tracks distinct folders, not rows or passes, and a settings edit
/// clears every answer. The bench counts matches (deterministic) and times both paths; the oracle checks
/// every cached answer against the uncached match over random configs, edits and folders.
@MainActor
struct SidebarGroupRuleCacheCostTests {
    static let home = "/Users/you"

    /// A config with `rules` keys: folders, nested folders and globs, so the longest-key rule is exercised.
    static func config(rules: Int, seed: Int = 0) -> WorkspaceGroupConfig {
        var byCwd: [String: WorkspaceGroupConfig.Entry] = [:]
        for index in 0..<rules {
            let key = switch (index + seed) % 3 {
            case 0: "~/projects/p\(index)"
            case 1: "~/projects/p\(index)/sub"
            default: "~/glob\(index)/*"
            }
            byCwd[key] = WorkspaceGroupConfig.Entry(icon: "leaf.\(index)")
        }
        return WorkspaceGroupConfig(byCwd: byCwd)
    }

    /// One pass's anchor folders: `rows` rows spread over `distinct` folders (the sidebar's groups share them).
    static func anchors(rows: Int, distinct: Int) -> [String] {
        (0..<rows).map { row in
            let folder = row % distinct
            return folder % 2 == 0 ? "\(home)/projects/p\(folder)/sub/deeper" : "\(home)/glob\(folder)/x"
        }
    }

    /// Runs `passes` passes over `anchors` and returns the rule matches the cache ran.
    static func matches(passes: Int, anchors: [String], config: WorkspaceGroupConfig) -> Int {
        let cache = WorkspaceGroupConfig.EntryCache()
        for _ in 0..<passes {
            for anchor in anchors { _ = cache.entry(for: anchor, in: config, home: home) }
        }
        return cache.matchCount
    }

    @Test func ruleMatchesTrackDistinctFoldersNotRowsOrPasses() {
        let config = Self.config(rules: 24)
        let distinct = 40
        let small = Self.matches(passes: 5, anchors: Self.anchors(rows: 1_100, distinct: distinct), config: config)
        let large = Self.matches(passes: 5, anchors: Self.anchors(rows: 11_000, distinct: distinct), config: config)
        // Before: 1,100 x 5 = 5,500 matches at 1,100 rows and 55,000 at 11,000. After: one per distinct folder.
        #expect(small == distinct)
        #expect(large == distinct)
    }

    @Test func aSettingsEditClearsTheAnswers() {
        let cache = WorkspaceGroupConfig.EntryCache()
        let folder = "\(Self.home)/projects/p0/sub"
        let before = Self.config(rules: 4)
        #expect(cache.entry(for: folder, in: before, home: Self.home)?.key == "~/projects/p0")
        var edited = before
        edited.byCwd["~/projects/p0/sub"] = WorkspaceGroupConfig.Entry(icon: "star")
        #expect(cache.entry(for: folder, in: edited, home: Self.home)?.key == "~/projects/p0/sub")
        #expect(cache.entry(for: folder, in: edited, home: Self.home)?.entry.icon == "star")
        #expect(cache.matchCount == 2)
        #expect(cache.count == 1)
        // A different home folder is a different answer too.
        #expect(cache.entry(for: folder, in: edited, home: "/Users/other") == nil)
    }

    @Test func passTimeStaysFlatAtTenTimesTheRows() {
        let config = Self.config(rules: 24)
        func cachedPass(rows: Int) -> Duration {
            let anchors = Self.anchors(rows: rows, distinct: 40)
            let cache = WorkspaceGroupConfig.EntryCache()
            for anchor in anchors { _ = cache.entry(for: anchor, in: config, home: Self.home) } // warm
            let clock = ContinuousClock()
            return clock.measure {
                for anchor in anchors { _ = cache.entry(for: anchor, in: config, home: Self.home) }
            }
        }
        func uncachedPass(rows: Int) -> Duration {
            let anchors = Self.anchors(rows: rows, distinct: 40)
            return ContinuousClock().measure {
                for anchor in anchors { _ = config.entry(for: anchor, home: Self.home) }
            }
        }
        let cached1k = cachedPass(rows: 1_100), cached11k = cachedPass(rows: 11_000)
        let uncached1k = uncachedPass(rows: 1_100)
        print("SidebarGroupRuleCacheCost: uncached 1,100 rows \(uncached1k); cached 1,100 \(cached1k); cached 11,000 \(cached11k)")
        // Budget: a warm pass at 1,100 rows stays under 5 ms, and 10x the rows costs no more than about 10x
        // (one lookup per row; the rule match no longer runs).
        #expect(cached1k < .milliseconds(5))
        #expect(cached11k < cached1k * 20 + .milliseconds(2))
        #expect(cached1k < uncached1k)
    }

    /// Oracle: random configs, random edits and random folders; the cache always answers as the uncached
    /// match does.
    @Test(arguments: 0..<20) func cachedAnswersMatchTheUncachedMatch(seed: Int) {
        var rng = SplitMix64(seed: UInt64(seed) &+ 0x5EED)
        let cache = WorkspaceGroupConfig.EntryCache()
        var config = Self.config(rules: Int(rng.next() % 12) + 1, seed: seed)
        let folders = (0..<30).map { index -> String in
            switch rng.next() % 4 {
            case 0: "\(Self.home)/projects/p\(index % 12)"
            case 1: "\(Self.home)/projects/p\(index % 12)/sub/x"
            case 2: "\(Self.home)/glob\(index % 12)/y"
            default: "/elsewhere/\(index)"
            }
        }
        for _ in 0..<200 {
            if rng.next() % 10 == 0 { // a settings edit: add, drop or restyle a key
                let index = Int(rng.next() % 12)
                switch rng.next() % 3 {
                case 0: config.byCwd["~/projects/p\(index)"] = WorkspaceGroupConfig.Entry(icon: "edit.\(rng.next() % 5)")
                case 1: config.byCwd.removeValue(forKey: config.byCwd.keys.sorted().first ?? "")
                default: config.byCwd["~/glob\(index)/*"] = WorkspaceGroupConfig.Entry(color: nil, icon: "g\(index)")
                }
            }
            let folder: String? = rng.next() % 15 == 0 ? nil : folders[Int(rng.next() % UInt64(folders.count))]
            let cached = cache.entry(for: folder, in: config, home: Self.home)
            let direct = folder.flatMap { config.entry(for: $0, home: Self.home) }
            #expect(cached?.key == direct?.key)
            #expect(cached?.entry == direct?.entry)
        }
    }
}

/// A small seeded generator, so a failing seed replays.
private struct SplitMix64 {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
