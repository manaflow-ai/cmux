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

/// File-backed JSONL store for `app-actions*.jsonl` (writer) and merged reader
/// across both `app-actions*.jsonl` and `daemon-actions*.jsonl`.
public struct ActionJournalStore: Sendable {
    public let directory: URL
    public let rotation: ActionJournalRotation
    public let fileStem: String

    public init(
        directory: URL,
        rotation: ActionJournalRotation = ActionJournalRotation(),
        fileStem: String = "app-actions"
    ) {
        self.directory = directory
        self.rotation = rotation
        self.fileStem = fileStem
    }

    public func activeURL(stem: String? = nil) -> URL {
        directory.appendingPathComponent("\(stem ?? fileStem).jsonl")
    }

    public func rotatedURL(stem: String? = nil, index: Int) -> URL {
        directory.appendingPathComponent("\(stem ?? fileStem).\(index).jsonl")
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

    /// Appends `records` as NDJSON to the active file, rotating whenever adding
    /// the next record would exceed `rotation.maxFileBytes`. Called exclusively on the background writer queue.
    public func appendBatch(_ records: [ActionJournalRecord]) throws {
        guard !records.isEmpty else { return }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        let active = activeURL()
        var currentSize = (try? fm.attributesOfItem(atPath: active.path)[.size] as? NSNumber)?.uint64Value ?? 0
        var chunk = Data()
        chunk.reserveCapacity(records.count * 192)

        func flushChunk() throws {
            guard !chunk.isEmpty else { return }
            if !fm.fileExists(atPath: active.path) {
                fm.createFile(atPath: active.path, contents: chunk)
            } else {
                let handle = try FileHandle(forWritingTo: active)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: chunk)
            }
            chunk.removeAll(keepingCapacity: true)
        }

        for record in records {
            guard let encoded = try? encoder.encode(record.sanitized()) else { continue }
            let lineLen = UInt64(encoded.count + 1)
            if currentSize > 0 && currentSize &+ lineLen > rotation.maxFileBytes {
                try flushChunk()
                try rotate()
                currentSize = 0
            }
            chunk.append(encoded)
            chunk.append(0x0A)
            currentSize &+= lineLen
        }
        try flushChunk()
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

    /// Reads and merges all valid records from both `app-actions*.jsonl` and `daemon-actions*.jsonl`.
    public func readAll() -> [ActionJournalRecord] {
        let decoder = JSONDecoder()
        var out: [ActionJournalRecord] = []
        for stem in ["app-actions", "daemon-actions"] {
            for url in segmentsOldestFirst(stem: stem) {
                guard let data = try? Data(contentsOf: url),
                      let text = String(data: data, encoding: .utf8) else { continue }
                for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
                    guard let lineData = line.data(using: .utf8),
                          let record = try? decoder.decode(ActionJournalRecord.self, from: lineData)
                    else { continue }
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
