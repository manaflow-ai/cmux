import Foundation

/// Shares the extension hands the app, in the App Group: one folder per job (`ShareInbox/<id>/`)
/// with its items' files and, written last, `job.json`. A folder without `job.json` is a share
/// still being written (or one whose extension was killed: removed after
/// ``ShareLimits/abandonedAge``). The app claims a job by moving its whole folder into its own
/// container (``ShareJobStore``), so a job is taken once and its files leave the shared space.
/// Nothing polls: the app looks on launch, when the extension opens it, and on each return to the
/// foreground.
public struct ShareInbox: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    /// `<group>/ShareInbox`.
    public init(groupDirectory: URL) {
        self.init(directory: groupDirectory.appendingPathComponent("ShareInbox", isDirectory: true))
    }

    public static let jobFile = "job.json"

    public func folder(_ id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    /// A new job's empty folder, for the extension to put its items in.
    public func makeFolder(_ id: UUID) throws -> URL {
        let url = folder(id)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Brings `source` into the job's folder under a name of its own (a clone on APFS: a large
    /// video costs no copy time or space) and returns that name.
    public func adopt(_ source: URL, named name: String, into id: UUID) throws -> String {
        let folder = try makeFolder(id)
        let file = ShareFileName.unique(ShareFileName.safe(name), in: folder)
        try FileManager.default.copyItem(at: source, to: folder.appendingPathComponent(file))
        return file
    }

    /// Writes `data` into the job's folder as `name` (unique) and returns that name.
    public func write(_ data: Data, named name: String, into id: UUID) throws -> String {
        let folder = try makeFolder(id)
        let file = ShareFileName.unique(ShareFileName.safe(name), in: folder)
        try data.write(to: folder.appendingPathComponent(file), options: ShareFiles.whileUnlocked)
        return file
    }

    /// Finishes a share: its `job.json`, after every item is in the folder.
    public func commit(_ job: ShareJob) throws {
        for item in job.items where !ShareFileName.isPlain(item.file) {
            throw ShareFileName.Refused(name: item.file)
        }
        let folder = try makeFolder(job.id)
        try ShareFiles.encoder.encode(job).write(to: folder.appendingPathComponent(Self.jobFile), options: ShareFiles.whileUnlocked)
    }

    /// The extension gave up on a share it started (Cancel, a failed copy).
    public func discard(_ id: UUID) {
        try? FileManager.default.removeItem(at: folder(id))
    }

    /// The finished shares waiting, oldest first. Abandoned folders and shares older than
    /// ``ShareLimits/maxAge`` are removed.
    public func pending(now: Date = Date()) -> [ShareJob] {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isDirectoryKey]
        guard let folders = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) else { return [] }
        var jobs: [ShareJob] = []
        for folder in folders {
            guard UUID(uuidString: folder.lastPathComponent) != nil else { continue }
            let file = folder.appendingPathComponent(Self.jobFile)
            guard let data = try? Data(contentsOf: file) else {
                let date = (try? folder.resourceValues(forKeys: keys).contentModificationDate) ?? .distantPast
                if now.timeIntervalSince(date) >= ShareLimits.abandonedAge { try? FileManager.default.removeItem(at: folder) }
                continue
            }
            guard let job = try? ShareFiles.decoder.decode(ShareJob.self, from: data),
                  job.id.uuidString == folder.lastPathComponent,
                  now.timeIntervalSince(job.createdAt) < ShareLimits.maxAge else {
                try? FileManager.default.removeItem(at: folder)
                continue
            }
            jobs.append(job)
        }
        return jobs.sorted { $0.createdAt < $1.createdAt }
    }

    /// Moves job `id`'s folder into `store` and returns it; nil when it is gone or not finished.
    public func claim(_ id: UUID, into store: ShareJobStore) -> ShareJob? {
        let source = folder(id)
        guard FileManager.default.fileExists(atPath: source.appendingPathComponent(Self.jobFile).path) else { return nil }
        do {
            try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
            let target = store.folder(id)
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: source, to: target)
        } catch {
            return nil
        }
        return store.job(id)
    }

    /// Every pending job, claimed into `store`, oldest first.
    public func claimAll(into store: ShareJobStore, now: Date = Date()) -> [ShareJob] {
        pending(now: now).compactMap { claim($0.id, into: store) }
    }

    /// Sign-out.
    public func removeAll() {
        try? FileManager.default.removeItem(at: directory)
    }
}

/// The app's own shares, claimed from the inbox and kept until sent (in its container, never the
/// App Group): one folder per job, as in the inbox. A share that failed stays here for Retry, also
/// across launches.
public struct ShareJobStore: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    /// `Application Support/ShareJobs` of the running app.
    public static var app: ShareJobStore? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        return ShareJobStore(directory: base.appendingPathComponent("ShareJobs", isDirectory: true))
    }

    public func folder(_ id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    /// An item's file.
    public func file(of item: ShareJob.Item, in job: ShareJob) -> URL? {
        guard ShareFileName.isPlain(item.file) else { return nil }
        return folder(job.id).appendingPathComponent(item.file)
    }

    public func job(_ id: UUID) -> ShareJob? {
        guard let data = try? Data(contentsOf: folder(id).appendingPathComponent(ShareInbox.jobFile)),
              let job = try? ShareFiles.decoder.decode(ShareJob.self, from: data), job.id == id else { return nil }
        return job
    }

    /// Every kept job, oldest first; ones past ``ShareLimits/maxAge`` are removed.
    public func all(now: Date = Date()) -> [ShareJob] {
        guard let folders = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return [] }
        var jobs: [ShareJob] = []
        for folder in folders {
            guard let id = UUID(uuidString: folder.lastPathComponent) else { continue }
            guard let job = job(id), now.timeIntervalSince(job.createdAt) < ShareLimits.maxAge else {
                try? FileManager.default.removeItem(at: folder)
                continue
            }
            jobs.append(job)
        }
        return jobs.sorted { $0.createdAt < $1.createdAt }
    }

    /// The share was sent (or dismissed): its files go.
    public func remove(_ id: UUID) {
        try? FileManager.default.removeItem(at: folder(id))
    }

    public func removeAll() {
        try? FileManager.default.removeItem(at: directory)
    }
}

/// File names inside a job folder: plain (no path), never hidden, unique.
public enum ShareFileName {
    public struct Refused: Error, Equatable, Sendable {
        public var name: String
    }

    public static func isPlain(_ name: String) -> Bool {
        !name.isEmpty && (name as NSString).lastPathComponent == name && !name.hasPrefix(".") && name != ShareInbox.jobFile
    }

    /// `name` without path separators or a leading dot, at most 120 characters, keeping its extension.
    public static func safe(_ name: String) -> String {
        var cleaned = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        if cleaned.isEmpty || cleaned == ShareInbox.jobFile { cleaned = "Shared" }
        if cleaned.count > 120 {
            let ext = (cleaned as NSString).pathExtension
            let base = String((cleaned as NSString).deletingPathExtension.prefix(ext.isEmpty ? 120 : 110))
            cleaned = ext.isEmpty ? base : base + "." + ext
        }
        return cleaned
    }

    /// `name`, or `name 2.ext`, `name 3.ext`... when the folder has it.
    public static func unique(_ name: String, in folder: URL) -> String {
        guard FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path) else { return name }
        let ext = (name as NSString).pathExtension
        let base = (name as NSString).deletingPathExtension
        var index = 2
        while true {
            let candidate = ext.isEmpty ? "\(base) \(index)" : "\(base) \(index).\(ext)"
            if !FileManager.default.fileExists(atPath: folder.appendingPathComponent(candidate).path) { return candidate }
            index += 1
        }
    }
}
