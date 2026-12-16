import Foundation

/// Serializes browser record writes per tab, preserving every write's order
/// while allowing unrelated tabs to flush independently.
public final class BrowserTabRecordWriteQueue {
    private var writes: [String: Task<Void, Never>] = [:]

    public init() {}

    public func enqueue(_ key: String, operation: @escaping () async -> Void) {
        let previous = writes[key]
        writes[key] = Task {
            await previous?.value
            await operation()
        }
    }

    /// Waits until no queued write remains, including writes chained while a
    /// previous operation was being awaited.
    public func flush() async {
        while let (key, write) = writes.first {
            await write.value
            if writes[key] == write { writes[key] = nil }
        }
    }
}

/// Shared browser-tab persistence ordering used by the App composition root.
public enum BrowserTabPersistence {
    public static func flush(records: [() async -> Void], histories: [() async -> Void],
                             recordWrites: BrowserTabRecordWriteQueue) async {
        for flush in records { await flush() }
        let flushes = histories.map { flush in Task { await flush() } }
        for flush in flushes { await flush.value }
        await recordWrites.flush()
    }
}
