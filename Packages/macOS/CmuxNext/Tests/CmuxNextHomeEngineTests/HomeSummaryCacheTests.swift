import CmuxHomeCore
import CmuxNextCompat
import CmuxNextDaemon
@testable import CmuxNextHomeEngine
import Foundation
import Testing

/// What an inbox read costs the main thread to map its heads to Home rows (RFD 0226 slice 8).
/// Leo 2026-12-01: "clearly we're not folloinw gthe chrome rendering rendering model rfds", in reply to
/// the window's main thread being busy 268 of 279 times it was checked. Each read used to make one
/// `mapping.summary` bridge call per listed conversation; now an unchanged read makes none.
///
/// Prints `HOME-INBOX-MAPPING-COST n=.. before=.. after=.. us=..` per size: bridge calls of one
/// unchanged read before the cache (one per head) and after, and the median microseconds of that read
/// through the real rules.
@Suite(.serialized) struct HomeSummaryCacheTests {
    static func heads(_ count: Int, rev: UInt64 = 0) -> [CmuxNextDaemon.ConversationSummary] {
        (0..<count).map { index in
            CmuxNextDaemon.ConversationSummary(id: "conv-\(index)", title: "Workspace \(index)", participants: [],
                                               lastSeq: 0, rev: rev, createdAt: "2026-11-10T00:00:00Z",
                                               updatedAt: "2026-11-27T00:00:00Z")
        }
    }

    final class Counter: Sendable {
        let calls = Mutex(0)
        let chief = Mutex("Chief")
        var count: Int { calls.withLock { $0 } }
    }

    static func cache(_ counter: Counter) -> HomeSummaryCache {
        HomeSummaryCache(chiefName: { counter.chief.withLock { $0 } }, map: { head in
            counter.calls.withLock { $0 += 1 }
            return HomeCoreMapping.plainSummary(head, owner: .local)
        })
    }

    @Test func unchangedReadMakesNoBridgeCall() {
        let counter = Counter()
        let cache = Self.cache(counter)
        let heads = Self.heads(50)
        let first = cache.rows(heads)
        #expect(counter.count == 50)
        #expect(first.map(\.id.rawValue) == heads.map(\.id))
        let second = cache.rows(heads)
        #expect(counter.count == 50)
        #expect(second == first)
        #expect(cache.bridgeCalls == 50)
    }

    @Test func changedHeadMapsOnlyThatHead() {
        let counter = Counter()
        let cache = Self.cache(counter)
        var heads = Self.heads(20)
        _ = cache.rows(heads)
        heads[7] = Self.heads(8, rev: 3)[7]
        let rows = cache.rows(heads)
        #expect(counter.count == 21)
        #expect(rows[7].rev == 3)
    }

    @Test func chiefNameChangeMapsEveryHead() {
        let counter = Counter()
        let cache = Self.cache(counter)
        let heads = Self.heads(10)
        _ = cache.rows(heads)
        counter.chief.withLock { $0 = "Ada" }
        _ = cache.rows(heads)
        #expect(counter.count == 20)
    }

    @Test func droppedConversationIsEvicted() {
        let counter = Counter()
        let cache = Self.cache(counter)
        let heads = Self.heads(5)
        _ = cache.rows(heads)
        _ = cache.rows(Array(heads.prefix(3)))
        #expect(counter.count == 5)
        _ = cache.rows(heads)
        #expect(counter.count == 7)
    }

    @Test func singleHeadUsesAndFillsTheCache() {
        let counter = Counter()
        let cache = Self.cache(counter)
        let heads = Self.heads(4)
        _ = cache.rows(heads)
        _ = cache.row(heads[2])
        #expect(counter.count == 4)
        let changed = Self.heads(3, rev: 9)[2]
        #expect(cache.row(changed).rev == 9)
        #expect(counter.count == 5)
        _ = cache.rows([heads[0], heads[1], changed, heads[3]])
        #expect(counter.count == 5)
    }

    @Test func olderInboxReadCannotOverwriteNewerOwnerEvent() {
        let counter = Counter()
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let cache = HomeSummaryCache(chiefName: { counter.chief.withLock { $0 } }, map: { head in
            counter.calls.withLock { $0 += 1 }
            if head.rev == 1 {
                started.signal()
                release.wait()
            }
            return HomeCoreMapping.plainSummary(head, owner: .local)
        })
        let oldHead = Self.heads(1, rev: 1)[0]
        let newHead = Self.heads(1, rev: 2)[0]
        let inbox = DispatchWorkItem { _ = cache.rows([oldHead]) }
        DispatchQueue.global().async(execute: inbox)
        #expect(started.wait(timeout: .now() + 1) == .success)
        _ = cache.row(newHead)
        release.signal()
        inbox.wait()
        _ = cache.row(newHead)
        #expect(counter.count == 2)
    }

    @Test func olderOwnerEventCannotOverwriteNewerInboxRead() {
        let counter = Counter()
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let cache = HomeSummaryCache(chiefName: { counter.chief.withLock { $0 } }, map: { head in
            counter.calls.withLock { $0 += 1 }
            if head.rev == 1 {
                started.signal()
                release.wait()
            }
            return HomeCoreMapping.plainSummary(head, owner: .local)
        })
        let oldHead = Self.heads(1, rev: 1)[0]
        let newHead = Self.heads(1, rev: 2)[0]
        let ownerRow = Mutex<CmuxHomeCore.ConversationSummary?>(nil)
        let ownerEvent = DispatchWorkItem { ownerRow.withLock { $0 = cache.row(oldHead) } }
        DispatchQueue.global().async(execute: ownerEvent)
        #expect(started.wait(timeout: .now() + 1) == .success)
        _ = cache.rows([newHead])
        release.signal()
        ownerEvent.wait()
        #expect(ownerRow.withLock { $0?.rev } == 2)
        #expect(cache.row(newHead).rev == 2)
        #expect(counter.count == 2)
    }

    @Test func racingInboxDoesNotEvictNewerOmittedOwnerEvent() {
        let counter = Counter()
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let cache = HomeSummaryCache(chiefName: { counter.chief.withLock { $0 } }, map: { head in
            counter.calls.withLock { $0 += 1 }
            if head.id == "conv-0", head.rev == 2 {
                started.signal()
                release.wait()
            }
            return HomeCoreMapping.plainSummary(head, owner: .local)
        })
        let oldHeads = Self.heads(2, rev: 1)
        _ = cache.rows(oldHeads)
        let newA = Self.heads(1, rev: 2)[0]
        let newB = Self.heads(2, rev: 2)[1]
        let inbox = DispatchWorkItem { _ = cache.rows([newA]) }
        DispatchQueue.global().async(execute: inbox)
        #expect(started.wait(timeout: .now() + 1) == .success)
        _ = cache.row(newB)
        release.signal()
        inbox.wait()
        #expect(cache.row(newB).rev == 2)
        #expect(counter.count == 4)
    }

    @Test func olderInboxReadReturnsNewerOwnerEvent() {
        let counter = Counter()
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let cache = HomeSummaryCache(chiefName: { counter.chief.withLock { $0 } }, map: { head in
            counter.calls.withLock { $0 += 1 }
            if head.rev == 1 {
                started.signal()
                release.wait()
            }
            return HomeCoreMapping.plainSummary(head, owner: .local)
        })
        let oldHead = Self.heads(1, rev: 1)[0]
        let newHead = Self.heads(1, rev: 2)[0]
        let inboxRows = Mutex<[CmuxHomeCore.ConversationSummary]?>(nil)
        let inbox = DispatchWorkItem { inboxRows.withLock { $0 = cache.rows([oldHead]) } }
        DispatchQueue.global().async(execute: inbox)
        #expect(started.wait(timeout: .now() + 1) == .success)
        _ = cache.row(newHead)
        release.signal()
        inbox.wait()
        #expect(inboxRows.withLock { $0?.first?.rev } == 2)
        #expect(cache.row(newHead).rev == 2)
        #expect(counter.count == 2)
    }

    /// Through the real rules (`HomeCoreMapping.summary`): before = one call per head per read.
    @Test func inboxMappingCost() {
        for count in [50, 200, 1000] {
            let cache = HomeSummaryCache()
            let heads = Self.heads(count)
            let first = cache.rows(heads)
            let before = cache.bridgeCalls
            var samples: [Double] = []
            for _ in 0..<20 {
                let start = DispatchTime.now().uptimeNanoseconds
                #expect(cache.rows(heads) == first)
                samples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1000)
            }
            let start = DispatchTime.now().uptimeNanoseconds
            let uncached = heads.map(HomeCoreMapping.summary)
            let uncachedUs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1000
            #expect(uncached == first)
            let after = cache.bridgeCalls - before
            #expect(before == count)
            #expect(after == 0)
            let median = samples.sorted()[samples.count / 2]
            print("HOME-INBOX-MAPPING-COST n=\(count) before=\(count) after=\(after) beforeUs=\(Int(uncachedUs)) afterUs=\(Int(median))")
        }
    }
}
