import Foundation

/// Every list store's size against its cap, for Settings › Developer (cmux-next-ios/docs/infinite-lists.md,
/// rule 7): each quota of the shared list cache, and the saved-chat stores that live outside it in
/// Application Support under their own caps. The app makes one (the stores it measures are its own);
/// Settings only measures and shows it.
public struct ListStorageReport: Sendable {
    /// A store a row measures.
    public enum Store: Sendable, Hashable {
        /// One quota of the shared list cache.
        case shared(ListDiskQuota)
        /// The Chief history database (`ConversationTranscriptCache`).
        case chiefHistory
        /// The agent transcript cache (`AgentTranscriptCache`).
        case agentTranscripts
    }

    /// One store's size now.
    public struct Row: Sendable, Hashable, Identifiable {
        public var store: Store
        public var bytes: Int
        public var capBytes: Int
        public var id: Store { store }

        public init(store: Store, bytes: Int, capBytes: Int) {
            self.store = store
            self.bytes = bytes
            self.capBytes = capBytes
        }
    }

    /// A store outside the shared cache: its cap and how to measure it (off the main thread).
    public struct SavedStore: Sendable {
        public var store: Store
        public var capBytes: Int
        public var measure: @Sendable () async -> Int

        public init(store: Store, capBytes: Int, measure: @escaping @Sendable () async -> Int) {
            self.store = store
            self.capBytes = capBytes
            self.measure = measure
        }
    }

    public let cache: ListDiskCache
    public let saved: [SavedStore]

    public init(cache: ListDiskCache, saved: [SavedStore]) {
        self.cache = cache
        self.saved = saved
    }

    /// Every row: the shared cache's quotas in ``ListDiskQuota/allCases`` order, then the saved stores.
    @concurrent public func measure() async -> [Row] {
        let usage = cache.usage()
        var rows = usage.quotas.map { Row(store: .shared($0.quota), bytes: $0.bytes, capBytes: $0.capBytes) }
        for store in saved {
            rows.append(Row(store: store.store, bytes: await store.measure(), capBytes: store.capBytes))
        }
        return rows
    }

    /// The bytes of every regular file under `folder` (0 when it doesn't exist). Reads the disk: off
    /// the main thread.
    public static func directoryBytes(_ folder: URL) -> Int {
        let keys: [URLResourceKey] = [.fileSizeKey, .isRegularFileKey]
        guard let walk = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys) else { return 0 }
        var total = 0
        for case let url as URL in walk {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            total += values.fileSize ?? 0
        }
        return total
    }
}
