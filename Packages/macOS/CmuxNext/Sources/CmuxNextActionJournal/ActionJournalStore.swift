import CmuxNextCompat
import Darwin
public import Foundation

/// Configuration for size-rotated append-only action journal files.
public struct ActionJournalRotation: Equatable, Sendable {
    public var maxFileBytes: UInt64
    public var maxRotatedFiles: Int

    public init(maxFileBytes: UInt64 = 4 * 1024 * 1024, maxRotatedFiles: Int = 4) {
        self.maxFileBytes = max(1024, maxFileBytes)
        self.maxRotatedFiles = max(0, maxRotatedFiles)
    }
}

/// Compact persisted snapshot of currently user-closed workspaces and tabs (< 4 KiB)
/// so launch hydrates in < 1 ms without scanning rotated JSONL segments.
public struct UserClosedSnapshot: Codable, Equatable, Sendable {
    public var maxSeq: UInt64
    public var workspaceIDs: [String]
    public var workspaceKeys: [String]
    public var tabIDs: [String]
    public var surfaceIDs: [String]

    enum CodingKeys: String, CodingKey {
        case maxSeq = "max_seq"
        case workspaceIDs = "workspace_ids"
        case workspaceKeys = "workspace_keys"
        case tabIDs = "tab_ids"
        case surfaceIDs = "surface_ids"
    }

    public init(
        maxSeq: UInt64 = 0,
        workspaceIDs: [String] = [],
        workspaceKeys: [String] = [],
        tabIDs: [String] = [],
        surfaceIDs: [String] = []
    ) {
        self.maxSeq = maxSeq
        self.workspaceIDs = workspaceIDs
        self.workspaceKeys = workspaceKeys
        self.tabIDs = tabIDs
        self.surfaceIDs = surfaceIDs
    }
}

/// File-backed JSONL store for `app-actions*.jsonl` (writer) and newest-first early-stop
/// reader across both `app-actions*.jsonl` and `daemon-actions*.jsonl`.
///
/// Keeps a persistent POSIX append file descriptor, tracked byte size, and reusable
/// `JSONEncoder` on the background writer queue so each flush batch performs a single
/// `write()` syscall with zero per-batch `stat`/`open`/`seek`/`close` churn.
public final class ActionJournalStore: Sendable {
    public static let userClosedSnapshotFile = "user-closed.json"

    public let directory: URL
    public let rotation: ActionJournalRotation
    public let fileStem: String

    private struct WriterState: @unchecked Sendable {
        var fd: Int32 = -1
        var currentSize: UInt64 = 0
        var dirReady: Bool = false
        var chunk = Data()
        let encoder = JSONEncoder()
    }

    private let writer = Mutex<WriterState>(WriterState())

    public init(
        directory: URL,
        rotation: ActionJournalRotation = ActionJournalRotation(),
        fileStem: String = "app-actions"
    ) {
        self.directory = directory
        self.rotation = rotation
        self.fileStem = fileStem
    }

    deinit {
        writer.withLock { state in
            if state.fd >= 0 {
                Darwin.close(state.fd)
                state.fd = -1
            }
        }
    }

    public func activeURL(stem: String? = nil) -> URL {
        directory.appendingPathComponent("\(stem ?? fileStem).jsonl")
    }

    public func rotatedURL(stem: String? = nil, index: Int) -> URL {
        directory.appendingPathComponent("\(stem ?? fileStem).\(index).jsonl")
    }

    public func userClosedSnapshotURL() -> URL {
        directory.appendingPathComponent(Self.userClosedSnapshotFile)
    }

    public func readUserClosedSnapshot() -> UserClosedSnapshot? {
        guard let data = try? Data(contentsOf: userClosedSnapshotURL()) else { return nil }
        return try? JSONDecoder().decode(UserClosedSnapshot.self, from: data)
    }

    public func writeUserClosedSnapshot(_ snapshot: UserClosedSnapshot) {
        let url = userClosedSnapshotURL()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(snapshot)
            let tmp = directory.appendingPathComponent("\(Self.userClosedSnapshotFile).tmp.\(getpid())")
            try data.write(to: tmp, options: .atomic)
            _ = Darwin.rename(tmp.path, url.path)
        } catch {
            // Best-effort snapshot; JSONL remains authoritative.
        }
    }

    /// Existing segments for `stem`, oldest first.
    public func segmentsOldestFirst(stem: String) -> [URL] {
        let fm = FileManager.default
        var urls: [URL] = []
        if rotation.maxRotatedFiles > 0 {
            for index in stride(from: rotation.maxRotatedFiles, through: 1, by: -1) {
                let candidate = rotatedURL(stem: stem, index: index)
                if fm.fileExists(atPath: candidate.path) {
                    urls.append(candidate)
                }
            }
        }
        let active = activeURL(stem: stem)
        if fm.fileExists(atPath: active.path) {
            urls.append(active)
        }
        return urls
    }

    /// Existing segments for `stem`, newest first.
    public func segmentsNewestFirst(stem: String) -> [URL] {
        segmentsOldestFirst(stem: stem).reversed()
    }

    /// Formats missing UTC timestamps off-main and appends `records` as NDJSON to the
    /// active file, rotating whenever adding the next record would exceed `rotation.maxFileBytes`.
    public func appendBatch(_ records: [ActionJournalRecord]) throws {
        guard !records.isEmpty else { return }
        let activePath = activeURL().path
        try writer.withLock { state in
            if !state.dirReady {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                state.dirReady = true
            }
            if state.fd < 0 {
                try Self.openAppendHandle(path: activePath, state: &state)
            }
            state.chunk.removeAll(keepingCapacity: true)
            state.chunk.reserveCapacity(records.count * 192)

            for raw in records {
                var record = raw.sanitized()
                if record.at.isEmpty {
                    record.at = formatActionJournalUTC(record.atMs)
                }
                guard let encoded = try? state.encoder.encode(record) else { continue }
                let lineLen = UInt64(encoded.count + 1)
                if state.currentSize > 0 && state.currentSize &+ lineLen > rotation.maxFileBytes {
                    try Self.writeChunk(state: &state)
                    Self.closeHandle(state: &state)
                    try rotate()
                    state.currentSize = 0
                    try Self.openAppendHandle(path: activePath, state: &state)
                }
                state.chunk.append(encoded)
                state.chunk.append(0x0A)
                state.currentSize &+= lineLen
            }
            try Self.writeChunk(state: &state)
        }
    }

    private static func openAppendHandle(path: String, state: inout WriterState) throws {
        let fd = path.withCString { cPath in
            Darwin.open(cPath, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o644)
        }
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var st = stat()
        if fstat(fd, &st) == 0 && st.st_size > 0 {
            state.currentSize = UInt64(st.st_size)
        } else {
            state.currentSize = 0
        }
        state.fd = fd
    }

    private static func closeHandle(state: inout WriterState) {
        if state.fd >= 0 {
            Darwin.close(state.fd)
            state.fd = -1
        }
    }

    private static func writeChunk(state: inout WriterState) throws {
        guard !state.chunk.isEmpty, state.fd >= 0 else { return }
        let fd = state.fd
        var writeError: POSIXError?
        state.chunk.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            let total = raw.count
            // wakeup-allow: bounded POSIX write loop finishing one chunk buffer
            while written < total {
                let n = Darwin.write(fd, base.advanced(by: written), total - written)
                if n > 0 {
                    written += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    writeError = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    break
                }
            }
        }
        state.chunk.removeAll(keepingCapacity: true)
        if let writeError {
            Self.closeHandle(state: &state)
            throw writeError
        }
    }

    private func rotate() throws {
        let fm = FileManager.default
        if rotation.maxRotatedFiles == 0 {
            let active = activeURL()
            if fm.fileExists(atPath: active.path) {
                try? fm.removeItem(at: active)
            }
            return
        }
        let oldest = rotatedURL(index: rotation.maxRotatedFiles)
        if fm.fileExists(atPath: oldest.path) {
            try? fm.removeItem(at: oldest)
        }
        if rotation.maxRotatedFiles > 1 {
            for index in stride(from: rotation.maxRotatedFiles - 1, through: 1, by: -1) {
                let src = rotatedURL(index: index)
                let dst = rotatedURL(index: index + 1)
                if fm.fileExists(atPath: src.path) {
                    if fm.fileExists(atPath: dst.path) {
                        try? fm.removeItem(at: dst)
                    }
                    try? fm.moveItem(at: src, to: dst)
                }
            }
        }
        let active = activeURL()
        if fm.fileExists(atPath: active.path) {
            let first = rotatedURL(index: 1)
            if fm.fileExists(atPath: first.path) {
                try? fm.removeItem(at: first)
            }
            try fm.moveItem(at: active, to: first)
        }
    }

    /// Newest-first early-stopping query across `app-actions*.jsonl` and `daemon-actions*.jsonl`.
    /// Stops scanning older segments as soon as `query.limit` matches are collected or `sinceMs` is passed.
    public func queryNewestFirst(_ query: ActionJournalQuery) -> (entries: [ActionJournalRecord], scanned: Int) {
        let decoder = JSONDecoder()
        let cap = query.limit
        var merged: [ActionJournalRecord] = []
        var scanned = 0

        for stem in ["app-actions", "daemon-actions"] {
            var stemMatches: [ActionJournalRecord] = []
            for url in segmentsNewestFirst(stem: stem) {
                guard let data = try? Data(contentsOf: url), !data.isEmpty else { continue }
                var hitBeforeSince = false
                for line in data.split(separator: 0x0A, omittingEmptySubsequences: true).reversed() {
                    guard let record = try? decoder.decode(ActionJournalRecord.self, from: Data(line)) else {
                        continue
                    }
                    scanned &+= 1
                    let sanitized = record.sanitized()
                    if let sinceMs = query.sinceMs, sanitized.atMs < sinceMs {
                        hitBeforeSince = true
                        break
                    }
                    if query.matches(sanitized) {
                        stemMatches.append(sanitized)
                        if stemMatches.count >= cap {
                            break
                        }
                    }
                }
                if hitBeforeSince || stemMatches.count >= cap {
                    break
                }
            }
            merged.append(contentsOf: stemMatches)
        }

        merged.sort { ($0.atMs, $0.seq) < ($1.atMs, $1.seq) }
        if merged.count > cap {
            merged.removeFirst(merged.count - cap)
        }
        return (merged, scanned)
    }

    /// Reads and merges all valid records from both `app-actions*.jsonl` and `daemon-actions*.jsonl`.
    /// Used only as a one-time fallback when `user-closed.json` does not exist yet.
    public func readAll() -> [ActionJournalRecord] {
        let decoder = JSONDecoder()
        var out: [ActionJournalRecord] = []
        for stem in ["app-actions", "daemon-actions"] {
            for url in segmentsOldestFirst(stem: stem) {
                guard let data = try? Data(contentsOf: url), !data.isEmpty else { continue }
                for line in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
                    guard let record = try? decoder.decode(ActionJournalRecord.self, from: Data(line)) else {
                        continue
                    }
                    out.append(record.sanitized())
                }
            }
        }
        out.sort { ($0.atMs, $0.seq) < ($1.atMs, $1.seq) }
        return out
    }

    public func diskBytes() -> UInt64 {
        let fm = FileManager.default
        var total: UInt64 = 0
        for stem in ["app-actions", "daemon-actions"] {
            for url in segmentsOldestFirst(stem: stem) {
                let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value ?? 0
                total &+= size
            }
        }
        return total
    }
}
