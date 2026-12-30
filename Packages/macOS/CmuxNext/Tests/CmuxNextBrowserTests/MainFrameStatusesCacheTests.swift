@testable import CmuxNextBrowserCore
import Foundation
import Testing

@MainActor
struct MainFrameStatusesCacheTests {
    private static func url(_ suffix: String) throws -> URL {
        try #require(URL(string: "https://example.com/\(suffix)"))
    }

    @Test func fifoEvictionReplacesOldestURLWithoutWipingHotEntries() throws {
        let statuses = MainFrameStatuses(maxEntries: 3)
        let u1 = try Self.url("1")
        let u2 = try Self.url("2")
        let u3 = try Self.url("3")
        let u4 = try Self.url("4")

        statuses.record(url: u1, statusCode: 200)
        statuses.record(url: u2, statusCode: 304)
        statuses.record(url: u3, statusCode: 404)
        #expect(statuses.count == 3)

        // Updating an existing URL keeps all 3 entries cached.
        statuses.record(url: u1, statusCode: 201)
        #expect(statuses.count == 3)
        #expect(statuses.status(for: u1) == 201)

        // Adding a 4th URL evicts only the oldest (u1).
        statuses.record(url: u4, statusCode: 500)
        #expect(statuses.count == 3)
        #expect(statuses.status(for: u1) == nil)
        #expect(statuses.status(for: u2) == 304)
        #expect(statuses.status(for: u3) == 404)
        #expect(statuses.status(for: u4) == 500)
    }

    @Test func clearingNonHTTPResponseDoesNotWipeCacheOrCauseStaleEviction() throws {
        let statuses = MainFrameStatuses(maxEntries: 2)
        let u1 = try Self.url("a")
        let u2 = try Self.url("b")
        let u3 = try Self.url("c")

        statuses.record(url: u1, statusCode: 200)
        statuses.record(url: u2, statusCode: 202)
        // Clearing u1 with nil removes only u1 and leaves u2 intact.
        statuses.record(url: u1, statusCode: nil)
        #expect(statuses.count == 1)
        #expect(statuses.status(for: u1) == nil)
        #expect(statuses.status(for: u2) == 202)

        // Re-inserting u1 after clearing must not be evicted by its stale queue entry when u3 arrives.
        statuses.record(url: u1, statusCode: 204)
        #expect(statuses.count == 2)
        statuses.record(url: u3, statusCode: 206)
        #expect(statuses.count == 2)
        #expect(statuses.status(for: u2) == nil)
        #expect(statuses.status(for: u1) == 204)
        #expect(statuses.status(for: u3) == 206)
    }

    @Test func repeatedSetAndNilBelowCapacityBoundsQueueAndPreservesFifoOrder() throws {
        let statuses = MainFrameStatuses(maxEntries: 4)
        let uKeep1 = try Self.url("keep-1")
        let uKeep2 = try Self.url("keep-2")
        let u3 = try Self.url("fill-3")
        let u4 = try Self.url("fill-4")
        let u5 = try Self.url("fill-5")

        statuses.record(url: uKeep1, statusCode: 200)
        statuses.record(url: uKeep2, statusCode: 201)

        // Churn 200 set+nil cycles while count stays at 2 (< maxEntries == 4).
        for i in 0..<200 {
            let tmp = try Self.url("tmp-\(i)")
            statuses.record(url: tmp, statusCode: 202)
            statuses.record(url: tmp, statusCode: nil)
            #expect(statuses.count == 2)
            #expect(statuses.queuedSlotCount <= 8)
        }

        // Fill to capacity and add one more: oldest live entry (uKeep1) must be evicted first.
        statuses.record(url: u3, statusCode: 203)
        statuses.record(url: u4, statusCode: 204)
        statuses.record(url: u5, statusCode: 205)
        #expect(statuses.count == 4)
        #expect(statuses.queuedSlotCount <= 8)
        #expect(statuses.status(for: uKeep1) == nil)
        #expect(statuses.status(for: uKeep2) == 201)
        #expect(statuses.status(for: u3) == 203)
        #expect(statuses.status(for: u4) == 204)
        #expect(statuses.status(for: u5) == 205)

        // Clearing every live entry drops queued slots immediately to zero.
        for u in [uKeep2, u3, u4, u5] {
            statuses.record(url: u, statusCode: nil)
        }
        #expect(statuses.count == 0)
        #expect(statuses.queuedSlotCount == 0)
    }
}
