import CmuxNextCompat
public import Foundation

/// A macOS jetsam record (`JetsamEvent-*.ips`, bug type 298): the kernel's memory status when it ran out of
/// memory, every process's footprint, and the processes it killed with the reason (`low-swap`,
/// `per-process-limit`, `vm-pageshortage`). macOS writes it to `/Library/Logs/DiagnosticReports`, readable by the
/// admin group (`_analyticsusers`). It is the only record of a jetsam kill: the process gets SIGKILL, so no
/// handler of its own runs and macOS writes no crash report.
public nonisolated struct JetsamEventRecord: Sendable, Equatable {
    /// One process in the record. Pages are the record's `pageSize` (16 KB on Apple silicon).
    public struct Process: Sendable, Equatable {
        public var pid: Int32
        /// `p_name` (up to 32 bytes): the executable's file name, never a path.
        public var name: String
        /// The main executable's Mach-O UUID, lowercase with dashes.
        public var uuid: String
        /// Why jetsam killed it; nil when it lived.
        public var reason: String?
        /// Its physical footprint when the record was written, in megabytes.
        public var footprintMegabytes: Int
        /// Its lifetime peak physical footprint (`lifetimeMax`), in megabytes.
        public var peakFootprintMegabytes: Int
        /// Its age in seconds of awake time (the record counts `mach_absolute_time` ticks).
        public var uptimeSeconds: Int

        public init(pid: Int32, name: String, uuid: String, reason: String?, footprintMegabytes: Int,
                    peakFootprintMegabytes: Int, uptimeSeconds: Int) {
            self.pid = pid
            self.name = name
            self.uuid = uuid
            self.reason = reason
            self.footprintMegabytes = footprintMegabytes
            self.peakFootprintMegabytes = peakFootprintMegabytes
            self.uptimeSeconds = uptimeSeconds
        }
    }

    /// When macOS wrote the record.
    public var date: Date?
    /// Every process in the record.
    public var processes: [Process]
    /// The process with the largest footprint (the record's `largestProcess` names it; the pid is the largest
    /// footprint of that name).
    public var largest: Process?

    /// The file name macOS gives jetsam records.
    public static let fileNamePrefix = "JetsamEvent-"

    /// What a file holds.
    public enum Contents: Sendable, Equatable {
        case jetsam(JetsamEventRecord)
        /// Another report type: never read further.
        case other
        /// Not (yet) a whole JSON report: macOS may still be writing it.
        case incomplete
    }

    /// Reads one report: a JSON header line, then the JSON body.
    /// - Parameter ticksPerSecond: `mach_absolute_time` ticks per second (24 MHz on Apple silicon).
    public static func contents(of data: Data, ticksPerSecond: Double = JetsamEventRecord.machTicksPerSecond) -> Contents {
        guard let newline = data.firstIndex(of: UInt8(ascii: "\n")),
              let header = try? JSONSerialization.jsonObject(with: data[..<newline]) as? [String: Any] else { return .incomplete }
        guard (header["bug_type"] as? String) == "298" else { return .other }
        guard let body = try? JSONSerialization.jsonObject(with: data[data.index(after: newline)...]) as? [String: Any] else {
            return .incomplete
        }
        let pageBytes = (body["pageSize"] as? NSNumber)?.doubleValue
            ?? ((body["memoryStatus"] as? [String: Any])?["pageSize"] as? NSNumber)?.doubleValue ?? 16_384
        let megabytes = { (pages: Any?) in clamped(((pages as? NSNumber)?.doubleValue ?? 0) * pageBytes / 1_048_576) }
        let processes: [Process] = (body["processes"] as? [[String: Any]] ?? []).compactMap { entry in
            guard let pid = (entry["pid"] as? NSNumber)?.int32Value else { return nil }
            let ticks = (entry["age"] as? NSNumber)?.doubleValue ?? 0
            return Process(pid: pid, name: entry["name"] as? String ?? "unknown",
                           uuid: (entry["uuid"] as? String ?? "").lowercased(), reason: entry["reason"] as? String,
                           footprintMegabytes: megabytes(entry["rpages"]), peakFootprintMegabytes: megabytes(entry["lifetimeMax"]),
                           uptimeSeconds: ticksPerSecond > 0 ? clamped(ticks / ticksPerSecond) : 0)
        }
        let largestName = body["largestProcess"] as? String
        let largest = processes.filter { $0.name == largestName }.max { $0.footprintMegabytes < $1.footprintMegabytes }
        let date = (header["timestamp"] as? String).flatMap(SystemCrashReport.date)
            ?? (body["date"] as? String).flatMap(SystemCrashReport.date)
        return .jetsam(JetsamEventRecord(date: date, processes: processes, largest: largest))
    }

    /// `value` as an Int in 0...2^40 (a corrupt record's huge or NaN number never traps).
    static func clamped(_ value: Double) -> Int {
        value.isFinite ? Int(min(max(value, 0), 1_099_511_627_776)) : 0
    }

    /// `mach_absolute_time` ticks per second on this Mac.
    public static let machTicksPerSecond: Double = {
        var info = mach_timebase_info_data_t()
        guard mach_timebase_info(&info) == KERN_SUCCESS, info.numer > 0 else { return 1e9 }
        return 1e9 * Double(info.denom) / Double(info.numer)
    }()

    /// The processes jetsam killed whose executable is one of `uuids`.
    public func killed(among uuids: Set<String>) -> [Process] {
        processes.filter { $0.reason != nil && uuids.contains($0.uuid) }
    }

    /// The record's largest process when its executable is one of `uuids` and jetsam let it live: the system ran
    /// out of memory with a cmux process holding the most of it.
    public func largestLiving(among uuids: Set<String>) -> Process? {
        guard let largest, largest.reason == nil, uuids.contains(largest.uuid) else { return nil }
        return largest
    }

    /// The kill of `pid`, running one of `uuids` (the app's executable: a reused pid is another process), in the
    /// jetsam records in `directory` written at or after `since`; nil when none killed it. Reads the
    /// `JetsamEvent-*.ips` files modified since then, oldest first, until the kill (each up to about 10 MB; it runs
    /// once, at a launch after an unexplained end).
    public static func kill(of pid: Int32, uuids: Set<String>, since: Date, in directory: URL = JetsamEventRecord.standardDirectory,
                            maxBytes: Int = JetsamEventRecord.maxReportBytes) -> Process? {
        guard !uuids.isEmpty else { return nil }
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        let files = (try? FileManager.checked.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? []
        let recent = files.compactMap { url -> (url: URL, modified: Date)? in
            guard url.lastPathComponent.hasPrefix(fileNamePrefix), url.pathExtension == "ips",
                  let values = try? url.blockingResourceValues(forKeys: Set(keys)), let modified = values.contentModificationDate,
                  modified >= since, (values.fileSize ?? 0) <= maxBytes else { return nil }
            return (url, modified)
        }.sorted { $0.modified < $1.modified }
        for file in recent {
            guard let data = try? Data(blockingContentsOf: file.url), case .jetsam(let record) = contents(of: data) else { continue }
            if let process = record.processes.first(where: { $0.pid == pid && $0.reason != nil && uuids.contains($0.uuid) }) {
                return process
            }
        }
        return nil
    }

    /// Where macOS writes jetsam records (the system's report folder, not the user's).
    public static let standardDirectory = URL(filePath: "/Library/Logs/DiagnosticReports", directoryHint: .isDirectory)
    /// Records larger than this are not read (a record lists every process: about 10 MB with 13,000 kills).
    public static let maxReportBytes = 48 << 20
}

/// The Mach-O UUIDs (`LC_UUID`) of a bundle's executables: how a jetsam record, which names a process only by
/// its 32-byte `p_name` (`cmux` for the app and for the Rust multicall alike), is matched to this build.
public nonisolated struct MachOUUID {
    public nonisolated init() {}
    /// Every slice's UUID of the Mach-O file at `url` (lowercase with dashes); empty for anything else.
    public static func read(_ url: URL) -> [String] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 4096), head.count >= 8 else { return [] }
        let magic = head.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        // FAT_MAGIC / FAT_MAGIC_64, stored big-endian.
        if magic == 0xBEBA_FECA || magic == 0xBFBA_FECA {
            let is64 = magic == 0xBFBA_FECA
            let count = Int(bigEndian(head, at: 4))
            let entry = is64 ? 32 : 20
            return (0..<min(count, 8)).flatMap { index -> [String] in
                let base = 8 + index * entry
                guard base + entry <= head.count else { return [] }
                let offset = is64 ? UInt64(bigEndian(head, at: base + 8)) << 32 | UInt64(bigEndian(head, at: base + 12))
                    : UInt64(bigEndian(head, at: base + 8))
                guard (try? handle.seek(toOffset: offset)) != nil, let slice = try? handle.read(upToCount: 65_536) else { return [] }
                return thin(slice).map { [$0] } ?? []
            }
        }
        guard (try? handle.seek(toOffset: 0)) != nil, let slice = try? handle.read(upToCount: 65_536) else { return [] }
        return thin(slice).map { [$0] } ?? []
    }

    /// The UUID of a thin Mach-O image starting at `data`'s first byte.
    static func thin(_ data: Data) -> String? {
        guard data.count >= 32 else { return nil }
        let magic = littleEndian(data, at: 0)
        let headerSize: Int
        switch magic {
        case 0xFEED_FACF: headerSize = 32 // MH_MAGIC_64
        case 0xFEED_FACE: headerSize = 28 // MH_MAGIC
        default: return nil
        }
        let commands = Int(littleEndian(data, at: 16))
        var offset = headerSize
        for _ in 0..<commands {
            guard offset + 8 <= data.count else { return nil }
            let command = littleEndian(data, at: offset)
            let size = Int(littleEndian(data, at: offset + 4))
            guard size >= 8 else { return nil }
            if command == 0x1B, offset + 24 <= data.count { // LC_UUID
                let bytes = [UInt8](data[data.startIndex + offset + 8 ..< data.startIndex + offset + 24])
                return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                                   bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
                    .uuidString.lowercased()
            }
            offset += size
        }
        return nil
    }

    /// The UUIDs of the bundle's executables: `Contents/MacOS`, `Contents/Resources/bin` (the cmux-tui daemon
    /// and hosts, acpmux, the Chief host) and each helper app in `Contents/Frameworks` (the Chromium helpers),
    /// except `excluding` (the app's own executable, which the run marker reports).
    public static func bundleExecutables(at bundle: URL, excluding: URL? = nil) -> Set<String> {
        let contents = bundle.appending(path: "Contents", directoryHint: .isDirectory)
        var folders = [contents.appending(path: "MacOS"), contents.appending(path: "Resources/bin")]
        let frameworks = contents.appending(path: "Frameworks")
        for helper in (try? FileManager.checked.contentsOfDirectory(at: frameworks, includingPropertiesForKeys: nil)) ?? []
        where helper.pathExtension == "app" {
            folders.append(helper.appending(path: "Contents/MacOS"))
        }
        let skipped = excluding?.resolvingSymlinksInPath().path
        var uuids: Set<String> = []
        for folder in folders {
            for file in (try? FileManager.checked.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey])) ?? [] {
                // A symlink (acpmux -> cmux) is not a regular file: its target is read once, as itself.
                guard (try? file.blockingResourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                      file.resolvingSymlinksInPath().path != skipped else { continue }
                uuids.formUnion(read(file))
            }
        }
        return uuids
    }

    private static func littleEndian(_ data: Data, at offset: Int) -> UInt32 {
        data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }.littleEndian
    }

    private static func bigEndian(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(bigEndian: data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) })
    }
}
