import Foundation

/// The journal's files: NDJSON segments of ``ErrorEntry`` snapshots, newest line per
/// fingerprint wins. Appends go to the newest segment; once it passes the size limit the live
/// table is written to a new segment (temp file, then rename) and every older segment is
/// deleted, so disk use stays below about twice the limit. Every line it writes carries
/// `redaction` (``StoredErrorEntry``). Owned by ``ErrorJournal``, which serializes every call.
struct ErrorSegmentStore {
    let directory: URL
    let segmentBytes: Int
    /// The stamp of the lines this store writes: the journal's ``ErrorRedactor/rulesDigest``.
    let redaction: String
    private let files = FileManager()
    private let decoder = JSONDecoder()
    private let encoder: JSONEncoder
    private var current: URL?
    private var currentBytes = 0
    private var sequence = 0
    private var cleanupPending = false

    init(directory: URL, segmentBytes: Int, redaction: String) {
        self.directory = directory
        self.segmentBytes = segmentBytes
        self.redaction = redaction
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        self.encoder = encoder
        try? Self.protectDirectory(directory)
    }

    private static let prefix = "segment-"
    private static let suffix = ".ndjson"

    private func segments() -> [(sequence: Int, url: URL)] {
        let names = (try? files.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.compactMap { name -> (Int, URL)? in
            guard name.hasPrefix(Self.prefix), name.hasSuffix(Self.suffix),
                  let number = Int(name.dropFirst(Self.prefix.count).dropLast(Self.suffix.count)) else { return nil }
            return (number, directory.appendingPathComponent(name))
        }.sorted { $0.0 < $1.0 }
    }

    /// Reads every line, oldest first, with its stamp; a line that does not decode (a torn last
    /// write) is skipped. The journal re-redacts only lines another rule set wrote, and compacts
    /// when there is one anywhere, so a secret in shadowed history is still rewritten away.
    mutating func load() -> [StoredErrorEntry] {
        var entries: [StoredErrorEntry] = []
        let all = segments()
        for (_, url) in all {
            try? Self.protectFile(url)
            guard let data = try? Data(contentsOf: url) else { continue }
            var lineStart = data.startIndex
            let end = data.endIndex
            while lineStart < end {
                let lineEnd = data[lineStart..<end].firstIndex(of: 0x0A) ?? end
                if lineEnd > lineStart,
                   let entry = try? decoder.decode(StoredErrorEntry.self, from: data[lineStart..<lineEnd]) {
                    entries.append(entry)
                }
                lineStart = lineEnd < end ? data.index(after: lineEnd) : end
            }
        }
        if let last = all.last {
            current = last.url
            sequence = last.sequence
            currentBytes = ((try? files.attributesOfItem(atPath: last.url.path)[.size]) as? Int) ?? 0
        }
        return entries
    }

    /// Appends `changed`; compacts `all()` into a new segment first when the newest one is full.
    mutating func write(changed: [ErrorEntry], all: () -> [ErrorEntry]) throws {
        guard !changed.isEmpty else { return }
        if cleanupPending {
            try compact(all())
            return
        }
        let data = try lines(changed)
        if current == nil || currentBytes + data.count > segmentBytes {
            try compact(all())
            return
        }
        guard let current, let handle = try? FileHandle(forWritingTo: current) else {
            try compact(all())
            return
        }
        defer { try? handle.close() }
        try Self.protectFile(current)
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
        currentBytes += data.count
    }

    /// Writes `entries` as the only live segment and deletes the older ones.
    mutating func compact(_ entries: [ErrorEntry]) throws {
        try Self.protectDirectory(directory)
        let old = segments()
        sequence = (old.last?.sequence ?? sequence) + 1
        let name = Self.prefix + String(format: "%06d", sequence) + Self.suffix
        let url = directory.appendingPathComponent(name)
        let data = try lines(entries)
        try data.write(to: url, options: .atomic)
        try Self.protectFile(url)
        current = url
        currentBytes = data.count
        var firstRemovalError: (any Error)?
        for (_, oldURL) in old where oldURL != url {
            do { try files.removeItem(at: oldURL) }
            catch { if firstRemovalError == nil { firstRemovalError = error } }
        }
        if let firstRemovalError {
            cleanupPending = true
            throw firstRemovalError
        }
        cleanupPending = false
    }

    /// Bytes of every segment on disk.
    func diskBytes() -> Int {
        segments().reduce(0) { sum, segment in
            sum + (((try? files.attributesOfItem(atPath: segment.url.path)[.size]) as? Int) ?? 0)
        }
    }

    private func lines(_ entries: [ErrorEntry]) throws -> Data {
        var data = Data()
        data.reserveCapacity(entries.count * 256)
        for entry in entries {
            data.append(try encoder.encode(StoredErrorEntry(entry: entry, redaction: redaction)))
            data.append(UInt8(ascii: "\n"))
        }
        return data
    }

    static func protectDirectory(_ url: URL) throws {
        let files = FileManager.default
        try files.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    static func protectFile(_ url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
