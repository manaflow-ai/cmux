import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileFeed

/// MEM-CAP: the rows the Feed holds in memory are capped however far back the person reads.
/// Before, every page read back from disk (`loadOlderPage`) raised the window, so a reader who
/// walked back through 10,000 events held all 10,000. Now the window slides: past
/// `FeedStore.memoryCap` (1,000) its newest events go to disk and come back (`loadNewerPage`) as the
/// reader returns toward the top.
@MainActor
@Suite(.serialized) struct FeedMemoryCapTests {
    /// The cap the acceptance states, written out so the walk fails on a store without one.
    static let cap = 1000
    static let events = 10_000
    static let bodyBytes = 1024

    /// `count` events, oldest `e0`, newest last id, arriving the way a busy Mac's history does.
    static func store(events count: Int, ask: Int? = nil) -> FeedStore {
        let store = FeedStore(items: [], memoryPressure: MemoryPressure(observesSystem: false))
        store.useSpill(FeedSpillTests.spill())
        for start in stride(from: 0, to: count, by: 500) {
            store.mergeHistory((start..<min(count, start + 500)).map {
                FeedSpillTests.item($0, ask: $0 == ask, bytes: bodyBytes)
            })
        }
        return store
    }

    static func number(_ id: String) -> Int? { Int(id.dropFirst()) }

    /// The window is one run of consecutive events, newest first: in order, nothing twice, no gap.
    static func isOneRun(_ items: [FeedItem], skipping: Set<Int> = []) -> Bool {
        let numbers = items.compactMap { number($0.id) }
        guard numbers.count == items.count else { return false }
        return zip(numbers, numbers.dropFirst()).allSatisfy { newer, older in
            newer > older && ((older + 1)..<newer).allSatisfy(skipping.contains)
        }
    }

    /// 10,000 events, walked to the oldest a page at a time: the Feed never holds more than the cap,
    /// and what it holds in memory (`residentBytes`: its rows as JSON, the rows short of a page and
    /// the ids of the events on disk) stays flat once the window is full.
    @Test func walkingToTheOldestHoldsAtMostTheCap() async {
        let store = Self.store(events: Self.events)
        defer { store.useSpill(nil) }
        let rowBytes = (try? JSONEncoder().encode([FeedSpillTests.item(Self.events - 1, bytes: Self.bodyBytes)]))?.count ?? 0
        let startBytes = store.residentBytes()
        var maxRows = store.items.count, maxBytes = startBytes, atCapBytes = 0, steps = 0, over = 0
        while store.olderOnDisk > 0, steps < 200 {
            await store.loadOlderPage()
            steps += 1
            let bytes = store.residentBytes()
            maxRows = max(maxRows, store.items.count)
            maxBytes = max(maxBytes, bytes)
            if store.items.count > Self.cap { over += 1 }
            if atCapBytes == 0, store.items.count >= Self.cap { atCapBytes = bytes }
        }
        let endBytes = store.residentBytes()
        let line = "MEMCAP feed events=\(Self.events) body=\(Self.bodyBytes)B cap=\(Self.cap) steps=\(steps) maxRows=\(maxRows) endRows=\(store.items.count) row=\(rowBytes)B startBytes=\(startBytes) atCapBytes=\(atCapBytes) maxBytes=\(maxBytes) endBytes=\(endBytes)"
        print(line)
        Attachment.record(line, named: "memcap-walk-older.txt")
        #expect(store.olderOnDisk == 0)
        #expect(store.items.last?.id == "e0", "the walk did not reach the oldest event")
        #expect(over == 0, "\(over) of \(steps) pages left more than \(Self.cap) events in memory (at most \(maxRows))")
        #expect(maxRows <= Self.cap)
        // Flat: once the window is full, the reading moves by the ids on disk, never by rows.
        #expect(atCapBytes > 0 && maxBytes <= atCapBytes + atCapBytes / 10, "memory grew past the cap: \(atCapBytes) at the cap, \(maxBytes) at most")
        // The bound: the cap's rows, a page short on each spill, and 16 bytes per event's id.
        let bound = (Self.cap + 2 * 100) * rowBytes + Self.events * 16
        #expect(maxBytes <= bound, "\(maxBytes) bytes held, bound \(bound)")
    }

    /// A filter with few matches reads back from disk until it reaches the cap, and stops there.
    @Test func aFilteredFeedReadsBackNoMoreThanTheCap() async {
        let store = Self.store(events: Self.events)
        defer { store.useSpill(nil) }
        store.filter = .errors
        var maxRows = store.items.count, steps = 0
        while steps < 200 {
            let before = (store.olderOnDisk, store.items.count)
            await store.loadOlderPage()
            steps += 1
            maxRows = max(maxRows, store.items.count)
            if (store.olderOnDisk, store.items.count) == before { break }
        }
        #expect(maxRows <= Self.cap, "a filtered Feed held \(maxRows) events")
        #expect(store.visibleItems.isEmpty)
    }
}

