import CmuxNextDesign
@testable import CmuxNextPalette
import Foundation
import Testing

@MainActor
struct PaletteFormatterCacheTests {
    private static let now = Date(timeIntervalSince1970: 1_766_500_000)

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

    @Test func tabSearchPlanRelativeMatchesFreshFormatterAndIsThreadSafe() async {
        let fresh = RelativeDateTimeFormatter()
        fresh.unitsStyle = .abbreviated
        fresh.dateTimeStyle = .named
        let deltas: [TimeInterval] = [-15, -300, -3_600, -86_400, -400_000, 0, 90]
        let expected = deltas.map { delta in
            let date = Self.now.addingTimeInterval(delta)
            return fresh.localizedString(for: min(date, Self.now), relativeTo: Self.now)
        }

        for (delta, want) in zip(deltas, expected) {
            #expect(TabSearchPlan.relative(Self.now.addingTimeInterval(delta), now: Self.now) == want)
        }

        // Exercise TabSearchPlan.relative concurrently across nonisolated tasks.
        let now = Self.now
        let results = await Self.concurrentTabSearchRelative(deltas: deltas, now: now)
        for batch in results {
            #expect(batch == expected)
        }
    }

    private nonisolated static func concurrentTabSearchRelative(deltas: [TimeInterval], now: Date) async -> [[String]] {
        await withTaskGroup(of: [String].self) { group in
            for _ in 0..<8 {
                group.addTask {
                    var outputs: [String] = []
                    for _ in 0..<25 {
                        outputs = deltas.map { TabSearchPlan.relative(now.addingTimeInterval($0), now: now) }
                    }
                    return outputs
                }
            }
            var batches: [[String]] = []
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
}
