#if DEBUG || CMUX_BENCH_HOOKS
import CmuxNextCompat
import Foundation

/// A launch's jsonl (``PerfStore``, on its queue only): `<directory>/<launch>.jsonl`, rotated past
/// ``PerfStore/fileLimit`` to `<launch>.1.jsonl` (one older part). Each part begins with a header line that says how
/// to read it: the uptime clock at a wall-clock time, the process, the build.
nonisolated struct PerfFile: Sendable {
    let current: URL
    let older: URL
    private(set) var bytes: UInt64 = 0
    private(set) var errors = 0
    private let header: Data

    /// Makes the folder, prunes older launches to ``PerfStore/directoryLimit`` and starts the file with its header.
    init(directory: URL, launch: String, header facts: [String: String]) {
        current = directory.appendingPathComponent(launch + ".jsonl")
        older = directory.appendingPathComponent(launch + ".1.jsonl")
        var fields: [String: Any] = facts
        fields["k"] = "header"
        fields["v"] = 1
        fields["launch"] = launch
        fields["pid"] = Int(ProcessInfo.processInfo.processIdentifier)
        fields["t"] = DispatchTime.now().uptimeNanoseconds
        fields["wall"] = Date().timeIntervalSince1970
        let line = (try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])) ?? Data("{}".utf8)
        header = line + Data("\n".utf8)
        do {
            try FileManager.checked.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            errors += 1
            return
        }
        Self.prune(directory, keeping: PerfStore.directoryLimit, except: [current.lastPathComponent, older.lastPathComponent])
        write(header, replacing: true)
    }

    /// Appends `data`, rotating first when it would take the file past the limit.
    mutating func append(_ data: Data) {
        if bytes + UInt64(data.count) > PerfStore.fileLimit {
            let files = FileManager.checked
            try? files.removeItem(at: older)
            do {
                try files.moveItem(at: current, to: older)
            } catch {
                errors += 1
            }
            bytes = 0
            write(header, replacing: true)
        }
        write(data, replacing: false)
    }

    private mutating func write(_ data: Data, replacing: Bool) {
        do {
            if replacing || !FileManager.checked.fileExists(atPath: current.path) {
                try data.blockingWrite(to: current)
                bytes = UInt64(data.count)
                return
            }
            let handle = try FileHandle(forWritingTo: current)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.blockingWrite(contentsOf: data)
            bytes += UInt64(data.count)
        } catch {
            errors += 1
        }
    }

    /// Deletes the oldest jsonl files of `directory` (by modification date) until the rest total at most `limit`
    /// bytes, never the ones named in `except`.
    static func prune(_ directory: URL, keeping limit: UInt64, except: Set<String>) {
        let files = FileManager.checked
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        guard let listed = try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys) else { return }
        var entries = listed.filter { $0.pathExtension == "jsonl" && !except.contains($0.lastPathComponent) }.map { url in
            let values = try? url.blockingResourceValues(forKeys: Set(keys))
            return (url: url, date: values?.contentModificationDate ?? .distantPast, size: UInt64(values?.fileSize ?? 0))
        }
        entries.sort { $0.date < $1.date }
        var total = entries.reduce(UInt64(0)) { $0 + $1.size }
        for entry in entries where total > limit {
            try? files.removeItem(at: entry.url)
            total -= min(total, entry.size)
        }
    }
}
#endif
