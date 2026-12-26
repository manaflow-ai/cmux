import CmuxNextDesign
@testable import CmuxNextPalette
import Foundation
import Testing

@MainActor
struct PaletteFormatterCacheTests {
    private static let now = Date(timeIntervalSince1970: 1_766_500_000)

    @Test func paletteItemRelativeDateMatchesFreshFormatter() {
        let fresh = RelativeDateTimeFormatter()
        for delta: TimeInterval in [-30, -300, -7_200, -86_400, -604_800, 0] {
            let date = Self.now.addingTimeInterval(delta)
            #expect(PaletteItem.relativeDate(date, relativeTo: Self.now) == fresh.localizedString(for: date, relativeTo: Self.now))
        }
    }

    @Test func paletteFactsRelativeMatchesFreshFormatter() {
        let fresh = RelativeDateTimeFormatter()
        fresh.unitsStyle = .abbreviated
        fresh.dateTimeStyle = .named
        for delta: TimeInterval in [-30, -300, -7_200, -86_400, -604_800, 0, 120] {
            let date = Self.now.addingTimeInterval(delta)
            let expected = fresh.localizedString(for: min(date, Self.now), relativeTo: Self.now)
            #expect(PaletteFacts.relative(date, now: Self.now) == expected)
        }
    }

    @Test func tabSearchPlanReusesFormatterAndRankerIsThreadSafe() async {
        let fresh = RelativeDateTimeFormatter()
        fresh.unitsStyle = .abbreviated
        fresh.dateTimeStyle = .named
        let deltas: [TimeInterval] = [-15, -300, -3_600, -86_400, -400_000, 0, 90]
        let entries = deltas.enumerated().map { index, delta in
            TabSearchEntry(id: "closed-\(index)", kind: .terminal, title: "Tab \(index)",
                           order: index, state: .closed(closedAt: Self.now.addingTimeInterval(delta)))
        }
        let shared = TabSearchPlan.makeRelativeFormatter()
        let rowsWithShared = TabSearchPlan.rows(entries, style: .recent, now: Self.now, relativeFormatter: shared)
        let rowsDefault = TabSearchPlan.rows(entries, style: .recent, now: Self.now)
        #expect(rowsWithShared == rowsDefault)
        for row in rowsWithShared {
            if case .closed(let closedAt) = row.entry.state {
                #expect(row.accessory == fresh.localizedString(for: min(closedAt, Self.now), relativeTo: Self.now))
            }
        }

        // Exercise TabSearchRanker concurrently across nonisolated tasks.
        let ranker = TabSearchRanker()
        let expectedAccessories = rowsWithShared.map(\.accessory)
        let results = await Self.concurrentRankerSearch(ranker: ranker, entries: entries, now: Self.now)
        for batch in results {
            #expect(batch == expectedAccessories)
        }
    }

    private nonisolated static func concurrentRankerSearch(
        ranker: TabSearchRanker,
        entries: [TabSearchEntry],
        now: Date
    ) async -> [[String?]] {
        await withTaskGroup(of: [String?].self) { group in
            for _ in 0..<8 {
                group.addTask {
                    var accessories: [String?] = []
                    for _ in 0..<10 {
                        accessories = ranker.search(entries, query: "", style: .recent, includeClosed: true, limit: 50, now: now)
                            .map(\.row.accessory)
                    }
                    return accessories
                }
            }
            var batches: [[String?]] = []
            for await batch in group { batches.append(batch) }
            return batches
        }
    }

    @Test func recoveredDraftItemFormatsAccessoryMatchingFreshFormatter() {
        let directory = URL(fileURLWithPath: "/tmp/pfc-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let store = RecoveryDraftStore(directory: directory)
        let fresh = RelativeDateTimeFormatter()
        for delta: TimeInterval in [-45, -3_600, -172_800] {
            let savedAt = Self.now.addingTimeInterval(delta)
            let draft = RecoveryDraft(id: "draft:\(delta)", title: "notes.md", savedAt: savedAt,
                                      contents: Data("draft".utf8), filePath: "/tmp/notes.md")
            let item = RecoveredDraftPage.item(for: draft, store: store, now: Self.now)
            #expect(item.accessory == fresh.localizedString(for: savedAt, relativeTo: Self.now))
        }
    }

    @Test func tabSearchPlanDefaultFormatterIsThreadSafeAndMatchesExplicitFormatter() async {
        let entries = [-30.0, -3_600.0, -86_400.0].enumerated().map { index, delta in
            TabSearchEntry(id: "c-\(index)", kind: .terminal, title: "Closed \(index)",
                           order: index, state: .closed(closedAt: Self.now.addingTimeInterval(delta)))
        }
        let expected = TabSearchPlan.rows(entries, style: .recent, now: Self.now,
                                          relativeFormatter: TabSearchPlan.makeRelativeFormatter()).map(\.accessory)
        let batches = await Self.concurrentDefaultRows(entries: entries, now: Self.now)
        for accessories in batches {
            #expect(accessories == expected)
        }
    }

    private nonisolated static func concurrentDefaultRows(entries: [TabSearchEntry], now: Date) async -> [[String?]] {
        await withTaskGroup(of: [String?].self) { group in
            for _ in 0..<8 {
                group.addTask {
                    TabSearchPlan.rows(entries, style: .recent, now: now).map(\.accessory)
                }
            }
            var out: [[String?]] = []
            for await batch in group { out.append(batch) }
            return out
        }
    }
}
