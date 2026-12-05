import CmuxMobileModel
import Foundation

/// How fast each way of keeping a Mac's rows on disk is on this device (`WorkspaceRowDisk.Kind`):
/// the same rows through the SQLite table and through the append-only file, each in a scratch
/// folder of its own. For the performance dashboard's "Disk speed" test; it measures the disk
/// work alone, without the JSON parse a row read back also pays.
public enum WorkspaceRowDiskBench {
    public struct Result: Codable, Sendable, Equatable {
        /// `sqlite` or `file`.
        public var kind: String
        public var rows: Int
        public var bytesPerRow: Int
        /// Every row in one write, as a whole list from the Mac writes them (ms).
        public var writeAllMs: Double
        /// One row read back by key, picked at random (microseconds: the median, the 95th
        /// percentile and the slowest of `reads`).
        public var reads: Int
        public var readMedianUs: Double
        public var readP95Us: Double
        public var readSlowestUs: Double
        /// Rows written again in batches of `batch`, as rows leave memory (microseconds a row).
        public var batch: Int
        public var rewriteUsPerRow: Double
        /// The slowest of those batches (ms): the file writes itself afresh now and then.
        public var rewriteSlowestBatchMs: Double
        public var megabytesOnDisk: Double
    }

    /// One workspace of two panes and four tabs as the Mac sends it, about 1.3 kB of JSON.
    static func row(_ index: Int, round: Int = 0) -> Data {
        let base = index * 10
        func tab(_ offset: Int, agent: Bool) -> [String: Any] {
            var tab: [String: Any] = ["surface": base + offset, "kind": "pty", "title": "codex: fix the flaky reconnect test \(index) r\(round)",
                                      "cwd": "/Users/someone/Development/project-\(index % 40)/worktrees/task-\(index)"]
            if agent { tab["conversation"] = ["agent_session": ["session": "0199c0de-5eed-7000-8000-\(base + offset)", "harness": "codex"]] }
            return tab
        }
        let row: [String: Any] = ["id": index, "key": "w\(index)", "name": "Workspace \(index): the task at hand", "resource_id": "ws_\(index)",
                                  "screens": [["id": base, "active": true, "active_pane": base, "panes": [
                                      ["id": base, "active_tab": 0, "tabs": [tab(1, agent: true), tab(2, agent: false)]],
                                      ["id": base + 5, "active_tab": 0, "tabs": [tab(6, agent: true), tab(7, agent: false)]],
                                  ]]]]
        return (try? JSONSerialization.data(withJSONObject: row)) ?? Data()
    }

    /// Both kinds, one after the other, off the caller's thread.
    public static func run(rows: Int = 10_000, reads: Int = 2_000) async -> [Result] {
        let rows = max(100, min(rows, 50_000)), reads = max(10, min(reads, 20_000))
        return await Task.detached(priority: .userInitiated) {
            let records = (1...rows).map { (key: "w\($0)", data: row($0)) }
            return WorkspaceRowDisk.Kind.allCases.compactMap { measure($0, records: records, reads: reads) }
        }.value
    }

    static func measure(_ kind: WorkspaceRowDisk.Kind, records: [(key: String, data: Data)], reads: Int) -> Result? {
        let folder = WorkspaceRowFolder.current.appending(path: "bench-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        guard let disk = kind.make(directory: folder) else { return nil }
        func clock() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

        var began = clock()
        guard disk.write(records) else { return nil }
        let writeAll = Double(clock() - began) / 1_000_000

        var generator = SystemRandomNumberGenerator()
        var took: [UInt64] = []
        took.reserveCapacity(reads)
        var read = 0
        for _ in 0..<reads {
            let key = records[Int.random(in: 0..<records.count, using: &generator)].key
            began = clock()
            let data = disk.read(key)
            took.append(clock() - began)
            read += data?.count ?? 0
        }
        guard read > 0 else { return nil }
        took.sort()

        let batch = 75, rounds = max(1, min(40, records.count / batch))
        var rewritten = 0, slowest: UInt64 = 0, total: UInt64 = 0
        for round in 0..<rounds {
            let start = Int.random(in: 0...(records.count - batch), using: &generator)
            let again = (start..<(start + batch)).map { (key: records[$0].key, data: row($0 + 1, round: round + 1)) }
            began = clock()
            guard disk.write(again) else { return nil }
            let one = clock() - began
            total += one
            slowest = max(slowest, one)
            rewritten += batch
        }
        func microseconds(_ nanos: UInt64) -> Double { (Double(nanos) / 100).rounded() / 10 }
        return Result(kind: kind.rawValue, rows: records.count, bytesPerRow: records.reduce(0) { $0 + $1.data.count } / records.count,
                      writeAllMs: (writeAll * 10).rounded() / 10, reads: reads,
                      readMedianUs: microseconds(took[took.count / 2]), readP95Us: microseconds(took[min(took.count - 1, took.count * 95 / 100)]),
                      readSlowestUs: microseconds(took[took.count - 1]), batch: batch,
                      rewriteUsPerRow: microseconds(total / UInt64(max(1, rewritten))),
                      rewriteSlowestBatchMs: (Double(slowest) / 100_000).rounded() / 10,
                      megabytesOnDisk: (Double(disk.bytes) / 1_048_576 * 100).rounded() / 100)
    }
}
