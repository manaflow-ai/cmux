import AppKit
import CmuxNextCompat
@testable import CmuxNextUpdatedCard
import Testing

@MainActor
@Suite(.serialized)
struct UpdatedCardIslandCacheTests {
    private final class StubSource: UpdatedCardDataSource {
        var emit: (@MainActor (UpdatedCardText?, Bool) -> Void)?
        func start(onUpdate: @escaping @MainActor (UpdatedCardText?, Bool) -> Void) { emit = onUpdate }
        func cancel() { emit = nil }
    }

    private func makeText(_ version: String) -> UpdatedCardText {
        UpdatedCardText(
            headline: "Updated to Nightly",
            name: "Nightly",
            version: version,
            shortVersion: version,
            line: "Performance improvements",
            versionLine: "Version \(version)"
        )
    }

    @Test func renderSkipsRedundantUpdatesAndHeightCallbacksWhenUnchanged() {
        let source = StubSource()
        let island = UpdatedCardIsland(source: source)
        defer { island.close() }

        var heightChanges = 0
        island.onHeightChange = { heightChanges += 1 }

        let v1 = makeText("1.0.1")
        source.emit?(v1, true)
        #expect(island.renderApplyCount == 1)
        #expect(heightChanges == 1)

        // Re-emitting identical text and loaded flag skips card writes and onHeightChange.
        source.emit?(v1, true)
        #expect(island.renderApplyCount == 1)
        #expect(heightChanges == 1)

        // Emitting updated text refreshes once and caches the new state.
        let v2 = makeText("1.0.2")
        source.emit?(v2, true)
        #expect(island.renderApplyCount == 2)
        #expect(heightChanges == 2)
        source.emit?(v2, true)
        #expect(island.renderApplyCount == 2)
        #expect(heightChanges == 2)
    }
}
