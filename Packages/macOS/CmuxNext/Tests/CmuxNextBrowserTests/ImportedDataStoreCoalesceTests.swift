import CmuxNextBrowserImport
import Foundation
import Testing

struct ImportedDataStoreCoalesceTests {
    @Test func coalescedMergesOverlappingAndTouchingRangesWithoutIndexSubscript() {
        let base = Date(timeIntervalSinceReferenceDate: 1_000)
        #expect(ImportedDataStore.coalesced([]).isEmpty)

        let single = [DateInterval(start: base, duration: 10)]
        #expect(ImportedDataStore.coalesced(single) == single)

        let r1 = DateInterval(start: base.addingTimeInterval(20), duration: 15) // 20..35
        let r2 = DateInterval(start: base, duration: 10)                       // 0..10
        let r3 = DateInterval(start: base.addingTimeInterval(10), duration: 5) // 10..15 (touching r2)
        let r4 = DateInterval(start: base.addingTimeInterval(25), duration: 5) // 25..30 (inside r1)
        let r5 = DateInterval(start: base.addingTimeInterval(30), duration: 10) // 30..40 (extends r1)

        let merged = ImportedDataStore.coalesced([r1, r2, r3, r4, r5])
        #expect(merged == [
            DateInterval(start: base, duration: 15),
            DateInterval(start: base.addingTimeInterval(20), duration: 20),
        ])
    }

    @Test func saveSingleReadAndRemoveImportedClearHistoryAndCookieSyncInOneWrite() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-import-store-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = ImportedDataStore(directory: tempDir)
        let browser = ImportBrowser(rawValue: "chrome")
        var source = ImportSourceRecord(
            browser: browser,
            profileDirectory: "Default",
            displayName: "Chrome",
            proposedProfileID: "p-chrome",
            targetProfileID: "p-chrome"
        )
        source.syncedHistoryFile = tempDir.appendingPathComponent("History")
        source.syncedCookieFile = tempDir.appendingPathComponent("Cookies")

        let batch = ImportBatch(source: source, kinds: [.history, .cookies])
        let firstSave = try await store.save(batch)
        #expect(firstSave.displaced == nil)
        #expect(await store.sources().count == 1)

        // Saving into a new target profile displaces the previous batch.
        var movedSource = source
        movedSource.targetProfileID = "p-work"
        let secondSave = try await store.save(ImportBatch(source: movedSource, kinds: [.history]))
        #expect(secondSave.displaced?.source.targetProfileID == "p-chrome")
        #expect(secondSave.saved.source.syncedCookieFile == source.syncedCookieFile)

        // removeImported stops both history and cookie sync in one atomic rewrite.
        let removed = try await store.removeImported(profile: "p-work")
        #expect(removed.count == 1)
        let remaining = await store.sources()
        #expect(remaining.count == 1)
        #expect(remaining.first?.syncedHistoryFile == nil)
        #expect(remaining.first?.syncedCookieFile == nil)
    }
}
