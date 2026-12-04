import CmuxMobileListKit
import Foundation
import Testing

/// The shared list disk cache (rule 7): quotas with hard caps, least recently used out first, a
/// 200 MB total, trims on a memory warning and low disk, empty after sign-out.
@Suite struct ListDiskCacheTests {
    final class Folder {
        let url = FileManager.default.temporaryDirectory.appending(path: "listdisk-\(UUID().uuidString)", directoryHint: .isDirectory)
        deinit { try? FileManager.default.removeItem(at: url) }
    }

    static func blob(_ bytes: Int, _ fill: UInt8 = 1) -> Data { Data(repeating: fill, count: bytes) }

    @Test func theQuotasAreTheRulesTableAndAddUpTo200MB() {
        let mb = 1 << 20
        #expect(ListDiskQuota.chiefTranscripts.capBytes == 64 * mb)
        #expect(ListDiskQuota.agentTranscripts.capBytes == 48 * mb)
        #expect(ListDiskQuota.feed.capBytes == 24 * mb)
        #expect(ListDiskQuota.workspaces.capBytes == 16 * mb)
        #expect(ListDiskQuota.windowSpill.capBytes == 32 * mb)
        #expect(ListDiskQuota.other.capBytes == 16 * mb)
        #expect(ListDiskQuota.allCases.reduce(0) { $0 + $1.capBytes } == 200 * mb)
        #expect(ListDiskCache.totalCapBytes == 200 * mb)
    }

    /// Filling each quota past its cap evicts its oldest entries first; the other quotas keep theirs.
    @Test func fillingEachQuotaEvictsTheOldestFirst() {
        let folder = Folder()
        let entry = 1_000
        let caps = Dictionary(uniqueKeysWithValues: ListDiskQuota.allCases.map { ($0, entry * 5) })
        let cache = ListDiskCache(directory: folder.url, caps: caps)
        for quota in ListDiskQuota.allCases {
            for index in 0..<8 { #expect(cache.write(Self.blob(entry), key: "k\(index)", quota: quota)) }
            let usage = cache.usage()[quota]
            #expect(usage.bytes == entry * 5)
            #expect(usage.bytes <= cache.capBytes(quota))
            // The three written first went; the newest five stay.
            for index in 0..<3 { #expect(cache.read("k\(index)", quota: quota) == nil) }
            for index in 3..<8 { #expect(cache.read("k\(index)", quota: quota) == Self.blob(entry)) }
        }
        #expect(cache.usage().totalBytes == entry * 5 * ListDiskQuota.allCases.count)
    }

    /// A read uses an entry: the entry read last is evicted last.
    @Test func aReadKeepsAnEntryLonger() {
        let folder = Folder()
        let cache = ListDiskCache(directory: folder.url, caps: [.feed: 3_000])
        cache.write(Self.blob(1_000), key: "a", quota: .feed)
        cache.write(Self.blob(1_000), key: "b", quota: .feed)
        cache.write(Self.blob(1_000), key: "c", quota: .feed)
        #expect(cache.read("a", quota: .feed) != nil)
        cache.write(Self.blob(1_000), key: "d", quota: .feed)
        #expect(cache.contains("a", quota: .feed))
        #expect(!cache.contains("b", quota: .feed))
    }

    /// The total never passes its cap, even when the quotas together would.
    @Test func theTotalNeverPassesItsCap() {
        let folder = Folder()
        let cache = ListDiskCache(directory: folder.url, totalCapBytes: 10_000)
        var index = 0
        for quota in ListDiskQuota.allCases {
            for _ in 0..<5 {
                cache.write(Self.blob(1_000), key: "k\(index)", quota: quota)
                index += 1
                #expect(cache.usage().totalBytes <= 10_000)
            }
        }
        #expect(cache.usage().totalBytes == 10_000)
        // The oldest went first: the first quota lost everything, the last kept everything.
        #expect(cache.usage()[ListDiskQuota.allCases.first!].entries == 0)
        #expect(cache.usage()[ListDiskQuota.allCases.last!].entries == 5)
    }

    /// The real caps: 200 MB of writes into every quota never take more than 200 MB, nor any quota past its own.
    @Test func theRealCapsHoldAtFullSize() throws {
        let folder = Folder()
        let cache = ListDiskCache(directory: folder.url)
        let chunk = Self.blob(4 << 20)
        for quota in ListDiskQuota.allCases {
            for index in 0..<((quota.capBytes / chunk.count) + 3) {
                cache.write(chunk, key: "\(quota.rawValue)-\(index)", quota: quota)
            }
            #expect(cache.usage()[quota].bytes <= quota.capBytes)
        }
        let usage = cache.usage()
        #expect(usage.totalBytes <= ListDiskCache.totalCapBytes)
        // What the index counts is what is on disk.
        #expect(try Self.bytesOnDisk(folder.url) == usage.totalBytes)
    }

    @Test func anEntryBiggerThanItsQuotaIsRefused() {
        let folder = Folder()
        let cache = ListDiskCache(directory: folder.url, caps: [.other: 1_000])
        #expect(cache.write(Self.blob(500), key: "small", quota: .other))
        #expect(!cache.write(Self.blob(1_001), key: "small", quota: .other))
        // The key's older entry does not stay behind the refused one.
        #expect(cache.read("small", quota: .other) == nil)
        #expect(cache.usage()[.other].bytes == 0)
    }

    /// A memory warning trims each quota to half its cap, the oldest first.
    @Test func aMemoryWarningTrimsToHalf() async throws {
        let folder = Folder()
        let cache = ListDiskCache(directory: folder.url, caps: [.feed: 10_000, .other: 10_000])
        for index in 0..<10 {
            cache.write(Self.blob(1_000), key: "f\(index)", quota: .feed)
            cache.write(Self.blob(1_000), key: "o\(index)", quota: .other)
        }
        // Through the notification, as the system posts it.
        let center = NotificationCenter()
        let observers = cache.observeSystemSignals(center: center)
        defer { observers.forEach(center.removeObserver) }
        center.post(name: ListDiskCache.memoryWarning, object: nil)
        try await Self.waitUntil { (try? Self.bytesOnDisk(folder.url)) == 10_000 }
        #expect(cache.usage()[.feed].bytes == 5_000)
        #expect(cache.usage()[.other].bytes == 5_000)
        #expect(cache.read("f4", quota: .feed) == nil)
        #expect(cache.read("f5", quota: .feed) != nil)
        #expect(try Self.bytesOnDisk(folder.url) == 10_000)
    }

    /// Low on disk, each quota goes down to a quarter of its cap; with room, nothing goes.
    @Test func lowDiskTrimsToAQuarter() {
        let folder = Folder()
        let free = FreeSpace(1 << 40)
        let cache = ListDiskCache(directory: folder.url, caps: [.workspaces: 8_000], lowDiskBytes: 1 << 30,
                                  availableCapacity: { _ in free.bytes })
        for index in 0..<8 { cache.write(Self.blob(1_000), key: "w\(index)", quota: .workspaces) }
        #expect(!cache.checkDiskSpace())
        #expect(cache.usage()[.workspaces].bytes == 8_000)
        free.bytes = 100 << 20
        #expect(cache.checkDiskSpace())
        #expect(cache.usage()[.workspaces].bytes == 2_000)
        #expect(cache.contains("w7", quota: .workspaces))
        #expect(!cache.contains("w5", quota: .workspaces))
    }

    /// Writes check the free disk every 8 MB: a cache filling a full disk trims itself.
    @Test func writesCheckTheFreeDisk() {
        let folder = Folder()
        let cache = ListDiskCache(directory: folder.url, caps: [.chiefTranscripts: 16 << 20], availableCapacity: { _ in 0 })
        for index in 0..<4 { cache.write(Self.blob(3 << 20), key: "c\(index)", quota: .chiefTranscripts) }
        // 12 MB written; the check after 9 MB trimmed the quota to a quarter (4 MB: one entry), then one more.
        #expect(cache.usage()[.chiefTranscripts].bytes == 6 << 20)
    }

    /// Sign-out leaves every quota empty, on disk too, and an owner that started before writes nothing after.
    @Test func signOutLeavesItEmpty() async throws {
        let folder = Folder()
        let cache = ListDiskCache(directory: folder.url)
        for quota in ListDiskQuota.allCases { cache.write(Self.blob(2_000), key: "k", quota: quota) }
        let before = cache.epoch
        cache.removeAll()
        await cache.settle()
        #expect(cache.usage().totalBytes == 0)
        #expect(cache.usage().quotas.allSatisfy { $0.entries == 0 })
        #expect(try Self.bytesOnDisk(folder.url) == 0)
        #expect(!cache.write(Self.blob(10), key: "late", quota: .feed, epoch: before))
        #expect(cache.write(Self.blob(10), key: "new", quota: .feed, epoch: cache.epoch))
        // A cache opened again on the same folder finds only what was written after.
        let reopened = ListDiskCache(directory: folder.url)
        #expect(reopened.usage().totalBytes == 10)
    }

    /// A relaunch keeps the kept quotas in their use order, and drops the per-run one.
    @Test func aRelaunchKeepsKeptQuotasAndDropsTheWindowSpill() throws {
        let folder = Folder()
        let first = ListDiskCache(directory: folder.url)
        first.write(Self.blob(100), key: "feed/1", quota: .feed)
        first.write(Self.blob(100), key: "spill/1", quota: .windowSpill)
        let second = ListDiskCache(directory: folder.url)
        #expect(second.read("feed/1", quota: .feed) == Self.blob(100))
        #expect(second.read("spill/1", quota: .windowSpill) == nil)
        #expect(second.usage()[.windowSpill].bytes == 0)
    }

    /// Keys under the per-run prefix (a Feed or agent chat spill) are an earlier run's on the next
    /// launch: dropped, so they never count against a kept quota.
    @Test func aRelaunchDropsPerRunKeysOfAKeptQuota() throws {
        let folder = Folder()
        let first = ListDiskCache(directory: folder.url)
        first.write(Self.blob(100), key: ListDiskCache.perRunKeyPrefix + "rowspill.feed/acct/1", quota: .feed)
        first.write(Self.blob(100), key: "feed/kept", quota: .feed)
        let second = ListDiskCache(directory: folder.url)
        #expect(second.usage()[.feed].entries == 1)
        #expect(second.usage()[.feed].bytes == 100)
        #expect(try Self.bytesOnDisk(folder.url) == 100)
    }

    /// After a sign-out the next launch finds only the new, empty store, even before anything is
    /// written to it: the signed-out account's entries never come back.
    @Test func aRelaunchAfterSignOutStartsEmpty() async throws {
        let folder = Folder()
        let first = ListDiskCache(directory: folder.url)
        first.write(Self.blob(100), key: "chief/1", quota: .chiefTranscripts)
        first.removeAll()
        await first.settle()
        let second = ListDiskCache(directory: folder.url)
        #expect(second.usage().totalBytes == 0)
        #expect(second.read("chief/1", quota: .chiefTranscripts) == nil)
    }

    @Test func removeAllUnderAPrefixKeepsTheRest() {
        let folder = Folder()
        let cache = ListDiskCache(directory: folder.url)
        cache.write(Self.blob(10), key: "a/1", quota: .other)
        cache.write(Self.blob(10), key: "a/2", quota: .other)
        cache.write(Self.blob(10), key: "b/1", quota: .other)
        cache.removeAll(in: .other, keyPrefix: "a/")
        #expect(cache.usage()[.other].entries == 1)
        #expect(cache.contains("b/1", quota: .other))
    }

    // MARK: Helpers

    final class FreeSpace: @unchecked Sendable {
        // Written by the test between calls, read by the cache on the same thread.
        var bytes: Int64
        init(_ bytes: Int64) { self.bytes = bytes }
    }

    static func bytesOnDisk(_ folder: URL) throws -> Int {
        guard let walk = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { return 0 }
        var total = 0
        for case let url as URL in walk {
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if values.isRegularFile == true { total += values.fileSize ?? 0 }
        }
        return total
    }

    static func waitUntil(_ done: @escaping () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !done() {
            guard ContinuousClock.now < deadline else { Issue.record("timed out"); return }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
