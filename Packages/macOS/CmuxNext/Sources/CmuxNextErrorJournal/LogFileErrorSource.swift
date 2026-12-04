import CmuxNextWakeups
public import Foundation

/// Problems in a growing text log (acpmux `daemon.log`, the Chief host log): lines with a
/// `WARN`, `ERROR` or `FATAL` level word, and Rust panics (the `panicked at` line and the
/// message line after it). Reads only bytes appended since the last harvest; a replaced or
/// truncated file starts over; the first harvest reads at most the last ``firstReadBytes``.
/// Nothing reads at rest, so a file can grow by more than ``maxReadBytes`` between two demands:
/// the read then takes the newest ``maxReadBytes`` and skips the older part.
public struct LogFileErrorSource: ErrorHarvestSource {
    public let id: String
    /// The log file.
    public let url: URL
    /// The ``ErrorEvent/source`` of what it finds.
    public let source: String
    /// The first harvest of a file reads at most this many bytes from its end.
    public let firstReadBytes: Int
    /// One harvest reads at most this many new bytes, the newest ones; older new bytes are skipped.
    public let maxReadBytes: Int
    private let work = BackgroundWork(label: "com.cmuxterm.next.work.error-journal")

    /// Makes a log source.
    /// - Parameters:
    ///   - id: Cursor key; defaults to `log:<path>`.
    ///   - url: The log file; a missing file yields nothing.
    ///   - source: Event source name, e.g. `acpmux`.
    ///   - firstReadBytes: Tail read on the first harvest.
    ///   - maxReadBytes: Bound of one harvest.
    public init(id: String? = nil, url: URL, source: String, firstReadBytes: Int = 256 << 10,
                maxReadBytes: Int = 4 << 20) {
        self.id = id ?? "log:\(url.path)"
        self.url = url
        self.source = source
        self.firstReadBytes = firstReadBytes
        self.maxReadBytes = maxReadBytes
    }

    public func collect(after cursor: String?) async throws -> ErrorHarvest {
        try await work.run(.bestEffort, mayBlock: .files) { [self] in
            try collectSync(after: cursor)
        }
    }

    private func collectSync(after cursor: String?) throws -> ErrorHarvest {
        let files = FileManager()
        guard let attributes = try? files.attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.intValue else { return ErrorHarvest(events: [], cursor: cursor) }
        let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        var start: Int
        if let cursor, let saved = Self.parse(cursor), saved.inode == inode, saved.offset <= size {
            start = saved.offset
        } else if cursor == nil {
            start = max(0, size - firstReadBytes)
        } else {
            start = 0
        }
        // The first read of a file starts at its tail, and so does a read of more than the bound:
        // both can begin in the middle of a line.
        var startsMidLine = cursor == nil && start > 0
        if size - start > maxReadBytes {
            start = size - maxReadBytes
            startsMidLine = true
        }
        guard start < size, let handle = try? FileHandle(forReadingFrom: url) else {
            return ErrorHarvest(events: [], cursor: "\(inode):\(size)")
        }
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(start))
        let data = try handle.read(upToCount: min(size - start, maxReadBytes)) ?? Data()
        // Only complete lines; a partial last line waits for its newline.
        guard let lastNewline = data.lastIndex(of: UInt8(ascii: "\n")) else {
            return ErrorHarvest(events: [], cursor: "\(inode):\(start)")
        }
        let complete = data[data.startIndex...lastNewline]
        var text = String(decoding: complete, as: UTF8.self)
        if startsMidLine, let firstBreak = text.firstIndex(of: "\n") {
            text = String(text[text.index(after: firstBreak)...]) // the tail began mid-line
        }
        let events = LogLineParser(source: source, file: url.lastPathComponent).events(in: text)
        return ErrorHarvest(events: events, cursor: "\(inode):\(start + complete.count)")
    }

    private static func parse(_ cursor: String) -> (inode: UInt64, offset: Int)? {
        let parts = cursor.split(separator: ":")
        guard parts.count == 2, let inode = UInt64(parts[0]), let offset = Int(parts[1]) else { return nil }
        return (inode, offset)
    }
}
