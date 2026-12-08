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

    /// The list's launch cache (`LiveSnapshotStore`) taken through what the app does with it, on a
    /// scratch copy: a first save, a save after one workspace changed, one after a workspace moved
    /// to the top, one after ten closed, then read as the next launch reads it.
    public struct CacheResult: Codable, Sendable, Equatable {
        public var rows: Int
        public var firstSaveMs: Double
        public var megabytesOnDisk: Double
        /// One workspace renamed: the rows that save wrote (1 is the pass) and its time.
        public var oneChangeRowsWritten: Int
        public var oneChangeMs: Double
        /// The last workspace moved to the top, so every row has a new place: the rows written
        /// again (0 is the pass), the rows only given their new place, and the time.
        public var reorderRowsWritten: Int
        public var reorderRowsMoved: Int
        public var reorderMs: Double
        /// As the next launch: the first screen's rows and time, then the rest of the list.
        public var firstScreenRows: Int
        public var firstScreenMs: Double
        public var restRows: Int
        public var restMs: Double
        /// Rows that came back different from what was saved, missing, or too many (0 is the pass).
        public var rowsDiffering: Int
        /// Workspace contents written out and read back (`contents`).
        public var contents: ContentsResult?
    }

    /// Workspaces whose tabs were made to leave memory (`WorkspacePayloads`) and were then read
    /// back and compared with what they were made from.
    public struct ContentsResult: Codable, Sendable, Equatable {
        public var workspaces: Int
        /// How many had their tabs on disk only when they were read (0 with the window off).
        public var fromDisk: Int
        /// Reading all of them back, and one of them (microseconds).
        public var readBackMs: Double
        public var readUs: Double
        /// Workspaces whose tabs came back different (0 is the pass), and tabs the disk did not give back.
        public var differing: Int
        public var lost: Int
    }

    /// `count` workspaces of four tabs, taken out of memory and read back, off the caller's thread.
    public static func contents(workspaces count: Int = 3_000) async -> ContentsResult {
        let count = max(100, min(count, 20_000))
        return await Task.detached(priority: .userInitiated) {
            let stamp = UUID().uuidString.prefix(8)
            func clock() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
            let expected: [[WorkspaceTab]] = (0..<count).map { index in
                (0..<4).map { tab in
                    WorkspaceTab(id: "disk-test-\(stamp)-\(index)-\(tab)", kind: tab % 2 == 0 ? .agent : .terminal,
                                 title: "codex: fix the flaky reconnect test \(index)", subtitle: "~/Development/project-\(index % 40)",
                                 harness: tab % 2 == 0 ? "codex" : nil)
                }
            }
            let held = expected.enumerated().map { index, tabs in
                Workspace(id: "disk-test-\(stamp)-\(index)", macID: "disk-test-mac", title: "Workspace \(index)", directory: "", tabs: tabs, lastActivityAt: Date())
            }
            let payloads = WorkspacePayloads.shared
            payloads.passNow()
            let before = payloads.stats
            let fromDisk = held.reduce(0) { $0 + ($1.contentsInMemory ? 0 : 1) }
            let began = clock()
            var differing = 0
            for (index, workspace) in held.enumerated() where workspace.tabs != expected[index] { differing += 1 }
            let took = clock() - began
            let after = payloads.stats
            return ContentsResult(workspaces: count, fromDisk: fromDisk, readBackMs: (Double(took) / 100_000).rounded() / 10,
                                  readUs: fromDisk > 0 ? (Double(took) / Double(fromDisk) / 100).rounded() / 10 : 0,
                                  differing: differing, lost: after.lost - before.lost)
        }.value
    }

    /// The launch cache's round trip with `rows` workspaces of four tabs, off the caller's thread.
    /// Nil when the scratch copy could not be read back at all.
    public static func launchCache(rows: Int = 5_000) async -> CacheResult? {
        let count = max(100, min(rows, LiveSnapshotStore.maxRowsPerMac))
        return await Task.detached(priority: .userInitiated) { await roundTrip(count) }.value
    }

    private static func roundTrip(_ count: Int) async -> CacheResult? {
        let folder = WorkspaceRowFolder.current.appending(path: "cache-bench-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let mac = MacDevice(id: "disk-test-mac", name: "Disk test", isOnline: true)
        let savedAt = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let account = "disk-test"
        func clock() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
        func ms(_ from: UInt64) -> Double { (Double(clock() - from) / 100_000).rounded() / 10 }
        func workspace(_ index: Int, title: String? = nil) -> Workspace {
            Workspace(id: "w\(index)", macID: mac.id, title: title ?? "Workspace \(index): the task at hand",
                      directory: "~/Development/project-\(index % 40)", branch: "task-\(index)",
                      tabs: (0..<4).map { WorkspaceTab(id: "w\(index)-t\($0)", kind: .terminal, title: "codex: fix the flaky reconnect test \(index)") },
                      lastActivityAt: savedAt.addingTimeInterval(-Double(index)))
        }
        /// The list in the Mac's own order: each row says its place.
        func placed(_ rows: [Workspace]) -> [Workspace] {
            rows.enumerated().map { place, row in
                var row = row
                row.sidebarIndex = place
                return row
            }
        }
        func snapshot(_ rows: [Workspace]) -> LiveSnapshot {
            LiveSnapshot(teamID: "disk-test", teamName: "Disk test", macs: [mac], linkedMacID: mac.id,
                         workspaces: [mac.id: .init(workspaces: rows, savedAt: savedAt)])
        }
        let store = LiveSnapshotStore(directory: folder)
        func save(_ rows: [Workspace]) -> (ms: Double, written: Int, moved: Int) {
            let before = store.disk
            let began = clock()
            store.save(snapshot(rows), accountID: account)
            store.flush()
            let after = store.disk
            return (ms(began), after.rowsWritten - before.rowsWritten, after.rowsMoved - before.rowsMoved)
        }

        var list = placed((0..<count).map { workspace($0) })
        let first = save(list)
        let megabytes = (Double(store.disk.bytesOnDisk) / 1_048_576 * 100).rounded() / 100

        list[count / 2] = workspace(count / 2, title: "Renamed while the test ran")
        list = placed(list)
        let one = save(list)

        let last = list.removeLast()
        list.insert(last, at: 0)
        list = placed(list)
        let reorder = save(list)

        list.removeLast(10)
        _ = save(list)

        // As the next launch: another store over the same folder.
        let next = LiveSnapshotStore(directory: folder)
        var began = clock()
        guard let head = next.loadFirstScreen(accountID: account) else { return nil }
        let firstScreenMs = ms(began)
        let firstScreen = head.workspaces[mac.id]?.workspaces ?? []
        began = clock()
        let rest = await next.loadRest(head, accountID: account)
        let restMs = ms(began)
        let loaded = rest[mac.id]?.workspaces ?? firstScreen
        let byID = Dictionary(loaded.map { ($0.id, $0) }, uniquingKeysWith: { kept, _ in kept })
        let differing = list.reduce(0) { $0 + (byID[$1.id] == $1 ? 0 : 1) } + max(0, loaded.count - list.count)
        next.flush()
        return CacheResult(rows: count, firstSaveMs: first.ms, megabytesOnDisk: megabytes,
                           oneChangeRowsWritten: one.written, oneChangeMs: one.ms,
                           reorderRowsWritten: reorder.written, reorderRowsMoved: reorder.moved, reorderMs: reorder.ms,
                           firstScreenRows: firstScreen.count, firstScreenMs: firstScreenMs,
                           restRows: loaded.count, restMs: restMs, rowsDiffering: differing, contents: nil)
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
