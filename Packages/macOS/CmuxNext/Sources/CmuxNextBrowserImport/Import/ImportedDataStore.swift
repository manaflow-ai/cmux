import CmuxNextCompat
public import Foundation

/// Imported data on disk: one JSON file per source profile under
/// `<directory>/<target profile>/`, plus `sources.json`, the mapping from each
/// source profile to its proposed and current cmux browser profile. A repeat
/// import of the same source replaces its file, so nothing is duplicated.
/// An actor: every read and write happens off the main thread.
public actor ImportedDataStore {
    public nonisolated let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    private var sourcesFile: URL { directory.appending(path: "sources.json") }

    private func batchFile(_ record: ImportSourceRecord) -> URL {
        let safe = record.sourceKey.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "_" }
        return directory.appending(path: record.targetProfileID, directoryHint: .isDirectory)
            .appending(path: String(safe) + ".json")
    }

    /// Saves `batch`, replacing its source's earlier one. The source's fences stay
    /// (Clear History ranges, removed pages and sites; ``ImportSourceRecord/keeps(_:)``):
    /// pages they cover are left out, so a re-import does not bring them back. Returns the batch as saved, and the earlier batch
    /// when it was in another profile (a re-import moved the source): its file is
    /// gone, and the caller takes its bookmarks and pages out of that profile.
    @discardableResult
    public func save(_ batch: ImportBatch) throws -> (saved: ImportBatch, displaced: ImportBatch?) {
        var batch = batch
        let existing = sources()
        if let earlier = existing.first(where: { $0.sourceKey == batch.source.sourceKey }) {
            batch.source = batch.source.fences(adding: earlier)
            // A re-import that brought no cookies (bookmarks only, or none written) keeps the cookies' sync.
            if batch.source.syncedCookieFile == nil { batch.source.syncedCookieFile = earlier.syncedCookieFile }
        }
        batch.history = batch.history.filter(batch.source.keeps)
        let file = batchFile(batch.source)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONCoders.encodeSecondsSince1970Sorted(batch).write(to: file, options: .atomic)
        var displaced: ImportBatch?
        var records: [ImportSourceRecord] = []
        records.reserveCapacity(existing.count + 1)
        for old in existing {
            if old.sourceKey == batch.source.sourceKey {
                if old.targetProfileID != batch.source.targetProfileID {
                    displaced = (try? Data(contentsOf: batchFile(old))).flatMap { try? JSONCoders.decodeSecondsSince1970(ImportBatch.self, from: $0) }
                    try? FileManager.default.removeItem(at: batchFile(old))
                }
            } else {
                records.append(old)
            }
        }
        records.append(batch.source)
        try JSONCoders.encodeSecondsSince1970Sorted(records).write(to: sourcesFile, options: .atomic)
        return (batch, displaced)
    }

    /// Every source mapping saved so far.
    public func sources() -> [ImportSourceRecord] {
        guard let data = try? Data(contentsOf: sourcesFile) else { return [] }
        return (try? JSONCoders.decodeSecondsSince1970([ImportSourceRecord].self, from: data)) ?? []
    }

    /// The proposed profile id already given to a source, so re-imports keep it.
    public func proposedProfileID(for sourceKey: String) -> String? {
        sources().first { $0.sourceKey == sourceKey }?.proposedProfileID
    }

    /// Sources an import put into another profile than their own (source key to that profile).
    public func movedSources() -> [String: String] {
        let moved = sources().filter { $0.targetProfileID != $0.proposedProfileID }
        return Dictionary(moved.map { ($0.sourceKey, $0.targetProfileID) }, uniquingKeysWith: { first, _ in first })
    }

    /// Sources whose data still sits in the default profile (imports made
    /// before browser profiles existed).
    public func sourcesInDefaultProfile() -> [ImportSourceRecord] {
        sources().filter { $0.targetProfileID == "default" }
    }

    /// Moves one source's saved batch into `profile` and records the new
    /// target. An unknown source is a no-op.
    public func retarget(_ sourceKey: String, to profile: String) throws {
        var records = sources()
        guard let index = records.firstIndex(where: { $0.sourceKey == sourceKey }) else { return }
        let old = records[index]
        guard old.targetProfileID != profile else { return }
        var moved = old
        moved.targetProfileID = profile
        let from = batchFile(old), to = batchFile(moved)
        if let data = try? Data(contentsOf: from), var batch = try? JSONCoders.decodeSecondsSince1970(ImportBatch.self, from: data) {
            batch.source = moved
            try FileManager.default.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONCoders.encodeSecondsSince1970Sorted(batch).write(to: to, options: .atomic)
            try? FileManager.default.removeItem(at: from)
        }
        records[index] = moved
        try JSONCoders.encodeSecondsSince1970Sorted(records).write(to: sourcesFile, options: .atomic)
    }

    /// Keep in Sync's sources: those whose history is read again on change.
    public func syncedSources() -> [ImportSourceRecord] {
        sources().filter { $0.syncedHistoryFile != nil }
    }

    /// Keep cookies in sync's sources: those whose cookie database is watched.
    public func cookieSyncedSources() -> [ImportSourceRecord] {
        sources().filter { $0.syncedCookieFile != nil }
    }

    /// Stops keeping one source's cookies in sync (its profile is gone, or its key was refused).
    public func stopCookieSync(sourceKey: String) throws {
        var records = sources()
        for index in records.indices where records[index].sourceKey == sourceKey { records[index].syncedCookieFile = nil }
        try JSONCoders.encodeSecondsSince1970Sorted(records).blockingWrite(to: sourcesFile, options: .atomic)
    }

    /// Keep in Sync: replaces one source's saved pages with a fresh read
    /// (less any its fences cover) and returns its record and the pages
    /// that are new or changed since the last read; nil when the source is
    /// unknown, no longer synced or its data was removed (nothing is written then).
    public func replaceHistory(_ sourceKey: String, with read: [ImportedHistoryEntry]) throws
        -> (record: ImportSourceRecord, changed: [ImportedHistoryEntry])? {
        guard let record = sources().first(where: { $0.sourceKey == sourceKey && $0.syncedHistoryFile != nil }),
              let data = try? Data(contentsOf: batchFile(record)), var batch = try? JSONCoders.decodeSecondsSince1970(ImportBatch.self, from: data) else { return nil }
        let pages = read.filter(record.keeps)
        let old = Set(batch.history)
        let changed = pages.filter { !old.contains($0) }
        guard !changed.isEmpty || pages.count != batch.history.count else { return (record, []) }
        batch.history = pages
        batch.importedAt = Date()
        try JSONCoders.encodeSecondsSince1970Sorted(batch).write(to: batchFile(record), options: .atomic)
        return (record, changed)
    }

    /// Turns Keep in Sync off for every source in `profile`, or for one source.
    public func stopSync(profile: String? = nil, sourceKey: String? = nil) throws {
        var records = sources()
        for index in records.indices where (profile == nil || records[index].targetProfileID == profile)
            && (sourceKey == nil || records[index].sourceKey == sourceKey) {
            records[index].syncedHistoryFile = nil
        }
        try JSONCoders.encodeSecondsSince1970Sorted(records).write(to: sourcesFile, options: .atomic)
    }

    /// Remove Imported Data: deletes every batch saved into `profile` and
    /// stops its sync; returns them so the caller takes their pages and
    /// bookmarks out of the live browser. The mapping stays, so importing
    /// again reuses the same profile.
    public func removeImported(profile: String) throws -> [ImportBatch] {
        let removed = batches(profile: profile)
        try? FileManager.default.removeItem(at: directory.appending(path: profile, directoryHint: .isDirectory))
        // Both history and cookie sync stop in one atomic sources.json rewrite.
        var records = sources()
        for index in records.indices where records[index].targetProfileID == profile {
            records[index].syncedHistoryFile = nil
            records[index].syncedCookieFile = nil
        }
        try JSONCoders.encodeSecondsSince1970Sorted(records).blockingWrite(to: sourcesFile, options: .atomic)
        return removed
    }

    /// Clear History: drops the saved imported pages of `profile` (nil: every
    /// profile) last visited at or after `since` (nil: all), so a cleared page
    /// does not come back at the next launch, and fences that time off from
    /// later Keep in Sync reads.
    public func forgetHistory(profile: String?, since: Date?) throws {
        let range = DateInterval(start: since ?? .distantPast, end: Date())
        try fence(profile: profile) { $0.clearedRanges = Self.coalesced(($0.clearedRanges ?? []) + [range]) }
    }

    /// Remove from History of one page in `profile`: its saved imported copy goes
    /// (it would come back at the next launch) and later reads and re-imports leave
    /// out its visits up to now.
    public func forgetPage(_ url: URL, profile: String) throws {
        let now = Date()
        try fence(profile: profile) { $0.removedPages = ($0.removedPages ?? [:]).merging([ImportSourceRecord.pageKey(url): now], uniquingKeysWith: max) }
    }

    /// Remove Site: every profile's saved imported pages of `host` go, fenced the same way.
    public func forgetSite(host: String) throws {
        let now = Date()
        try fence(profile: nil) { $0.removedSites = ($0.removedSites ?? [:]).merging([host.lowercased(): now], uniquingKeysWith: max) }
    }

    /// Adds a fence to every source in `profile` (nil: every profile) and drops the
    /// saved pages it now covers.
    private func fence(profile: String?, _ add: (inout ImportSourceRecord) -> Void) throws {
        var records = sources()
        for index in records.indices where profile == nil || records[index].targetProfileID == profile {
            add(&records[index])
            records[index] = records[index].compacted()
            guard let data = try? Data(contentsOf: batchFile(records[index])),
                  var batch = try? JSONCoders.decodeSecondsSince1970(ImportBatch.self, from: data) else { continue }
            let kept = batch.history.filter(records[index].keeps)
            guard kept.count != batch.history.count else { continue }
            batch.history = kept
            try JSONCoders.encodeSecondsSince1970Sorted(batch).write(to: batchFile(records[index]), options: .atomic)
        }
        try JSONCoders.encodeSecondsSince1970Sorted(records).write(to: sourcesFile, options: .atomic)
    }

    /// `ranges` sorted, with overlapping and touching ones merged: each Clear History
    /// ends now, so repeated clears collapse into a few fences instead of growing the record.
    public static func coalesced(_ ranges: [DateInterval]) -> [DateInterval] {
        guard ranges.count > 1 else { return ranges }
        let sorted = ranges.sorted { $0.start < $1.start }
        var iterator = sorted.makeIterator()
        guard var current = iterator.next() else { return [] }
        var merged: [DateInterval] = []
        merged.reserveCapacity(sorted.count)
        while let range = iterator.next() {
            if range.start <= current.end {
                if range.end > current.end {
                    current = DateInterval(start: current.start, end: range.end)
                }
            } else {
                merged.append(current)
                current = range
            }
        }
        merged.append(current)
        return merged
    }

    /// Every batch imported into `profile`.
    public func batches(profile: String) -> [ImportBatch] {
        let folder = directory.appending(path: profile, directoryHint: .isDirectory)
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.sorted { $0.path < $1.path }.compactMap { file in
            guard let data = try? Data(contentsOf: file) else { return nil }
            return try? JSONCoders.decodeSecondsSince1970(ImportBatch.self, from: data)
        }
    }
}
