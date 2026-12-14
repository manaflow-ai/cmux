import CmuxNextDesign
@testable import CmuxNextSidebar
import Foundation
import Testing

/// What a structural pass costs in row decorations (`cmux.sidebar.rows/1`), and that the cached copies equal a fresh
/// decoration. Leo 2026-11-27: "maybe we ought to optimize our ds & a for our tooling + whatever stuff wrt the
/// rendering of the app and whatnot". RFD 0226 section 5, item 3: every pass re-decorated every listed row whenever any
/// decoration existed, so at 1,100 rows a pass made 1,100 `decorated(by:)` calls. Now a pass with unchanged
/// decorations makes none, and an edit of k entries makes about k, at 1,100 rows and at 11,000.
@MainActor @Suite(.serialized) struct SidebarDecorationCacheCostTests {
    static let sizes = [1100, 11000]

    /// One decoration per tenth row (by id), plus one by title.
    static func decorations(_ count: Int, badge: String = "b") -> [String: SidebarRowDecoration] {
        var map: [String: SidebarRowDecoration] = [:]
        for i in stride(from: 0, to: count, by: 10) { map["wl-\(i)"] = SidebarRowDecoration(weight: .bold, badge: "\(badge)\(i)") }
        map["title:w5"] = SidebarRowDecoration(icon: "star")
        return map
    }

    @Test func aPassWithUnchangedDecorationsDecoratesNothing() {
        for count in Self.sizes {
            let sections = SidebarWorkspaceLookupCostTests.sections(count)
            var decorations = Self.decorations(count)
            let cache = SidebarDecorationCache()
            _ = cache.decorated(sections, decorations, version: 1)
            let first = cache.decorateCalls
            _ = cache.decorated(sections, decorations, version: 1)
            let unchanged = cache.decorateCalls - first
            // Edit 5 entries: only the rows they name re-decorate.
            for i in [0, 10, 20, 30, 40] { decorations["wl-\(i)"]?.badge = "edited" }
            let before = cache.decorateCalls
            _ = cache.decorated(sections, decorations, version: 2)
            let edited = cache.decorateCalls - before
            print("DECORATION-CACHE rows=\(count) first pass=\(first) unchanged pass=\(unchanged) 5-entry edit=\(edited) (was \(count) per pass)")
            #expect(first == count)
            #expect(unchanged == 0, "an unchanged pass at \(count) rows decorated \(unchanged) rows")
            #expect(edited == 5, "a 5-entry edit at \(count) rows decorated \(edited) rows")
        }
    }

    /// `SidebarSection.decorated` (the uncached pass) is the oracle: over random row patches, decoration edits by id
    /// and by title, removals and structural changes, the cached output equals it.
    @Test func cachedRowsMatchAFreshDecoration() {
        for seed in 1...40 as ClosedRange<UInt64> {
            var rng = LookupRNG(seed &* 17)
            var sections = SidebarWorkspaceLookupCostTests.sections(Int(rng.next() % 60) + 1, seed: seed)
            var decorations = Self.decorations(60)
            var version = 0
            let cache = SidebarDecorationCache()
            for _ in 0..<30 {
                switch rng.next() % 6 {
                case 0: // a row patch: new title or status
                    let id = "wl-\(rng.next() % 60)"
                    let retitle = rng.next() % 2 == 0, title = "w\(rng.next() % 10)", status = "s\(rng.next())"
                    sections = sections.map { section in
                        var section = section
                        section.nodes = section.nodes.map { node in
                            func patch(_ ws: SidebarWorkspace) -> SidebarWorkspace {
                                guard ws.id.rawValue == id else { return ws }
                                var ws = ws
                                if retitle { ws.title = title } else { ws.status = status }
                                return ws
                            }
                            switch node {
                            case let .workspace(ws): return .workspace(patch(ws))
                            case let .group(g): var g = g; g.workspaces = g.workspaces.map(patch); return .group(g)
                            case .item: return node
                            }
                        }
                        return section
                    }
                case 1: // an entry edited or added by id
                    decorations["wl-\(rng.next() % 60)"] = SidebarRowDecoration(weight: .medium, badge: "e\(rng.next() % 4)")
                    version += 1
                case 2: // an entry by title
                    decorations["title:w\(rng.next() % 10)"] = SidebarRowDecoration(icon: rng.next() % 2 == 0 ? "star" : "bolt")
                    version += 1
                case 3: // an entry removed
                    let keys = decorations.keys.sorted()
                    if !keys.isEmpty, case let key = keys[Int(rng.next() % UInt64(keys.count))] {
                        decorations[key] = nil
                        version += 1
                    }
                case 4: // structural: a new list
                    sections = SidebarWorkspaceLookupCostTests.sections(Int(rng.next() % 60) + 1, seed: rng.next())
                default: // all decorations cleared, or restored
                    decorations = decorations.isEmpty ? Self.decorations(60) : [:]
                    version += 1
                }
                #expect(cache.decorated(sections, decorations, version: version) == SidebarSection.decorated(sections, decorations),
                        "seed \(seed)")
            }
        }
    }
}
