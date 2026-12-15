import Foundation
import Observation

/// One saved New Task draft, as the drafts list shows it and as it is written to disk: what the
/// composer held, its photos by id (their bytes live in their own files), and when it was saved.
public struct SavedTaskDraft: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var updatedAt: Date
    public var prompt: String
    public var imageIDs: [String]
    /// The files by id and name (their bytes live in their own files, as the photos').
    public var files: [SavedTaskFile]
    public var picks: [TaskAgentPick]
    public var macID: String?
    public var directory: String?
    public var name: String
    public var launch: TaskLaunch

    public struct SavedTaskFile: Codable, Hashable, Sendable {
        public var id: String
        public var name: String
    }

    public init(_ draft: TaskDraft, updatedAt: Date) {
        id = draft.id
        self.updatedAt = updatedAt
        prompt = draft.prompt
        imageIDs = draft.images.map(\.id)
        files = draft.files.map { SavedTaskFile(id: $0.id, name: $0.name) }
        picks = draft.picks
        macID = draft.macID
        directory = draft.directory
        name = draft.name
        launch = draft.launch
    }

    private enum CodingKeys: String, CodingKey {
        case id, updatedAt, prompt, imageIDs, files, picks, macID, directory, name, launch
    }

    /// A draft written before files and the launch choice were kept reads with none and a chat.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        updatedAt = try c.decode(Date.self, forKey: .updatedAt)
        prompt = try c.decode(String.self, forKey: .prompt)
        imageIDs = try c.decodeIfPresent([String].self, forKey: .imageIDs) ?? []
        files = try c.decodeIfPresent([SavedTaskFile].self, forKey: .files) ?? []
        picks = try c.decodeIfPresent([TaskAgentPick].self, forKey: .picks) ?? []
        macID = try c.decodeIfPresent(String.self, forKey: .macID)
        directory = try c.decodeIfPresent(String.self, forKey: .directory)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        launch = try c.decodeIfPresent(TaskLaunch.self, forKey: .launch) ?? .chat
    }

    /// Every bytes file this draft names: its photos and its files.
    var blobIDs: [String] { imageIDs + files.map(\.id) }

    /// The list's first line: the prompt's first line, else the name, else "No prompt yet".
    public var title: String {
        let line = prompt.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: \.isNewline).first
            .map(String.init) ?? ""
        if !line.isEmpty { return line }
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return typed.isEmpty ? "No prompt yet" : typed
    }

    public var hasPrompt: Bool { !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// The same content, whenever it was saved (a resumed draft left unchanged is not "changed").
    func sameContent(as other: SavedTaskDraft) -> Bool {
        var a = self, b = other
        a.updatedAt = .distantPast
        b.updatedAt = .distantPast
        return a == b
    }
}

extension SavedTaskDraft {
    /// Newest first: by when each was saved, then by id, so every read (memory, disk, a page)
    /// agrees on one order.
    public static func newestFirst(_ a: SavedTaskDraft, _ b: SavedTaskDraft) -> Bool {
        TaskDraftCursor(a).precedes(TaskDraftCursor(b))
    }
}

/// Where the drafts list's next page starts: after this draft, in ``SavedTaskDraft/newestFirst(_:_:)`` order.
public struct TaskDraftCursor: Hashable, Sendable {
    public var updatedAt: Date
    public var id: UUID

    public init(_ draft: SavedTaskDraft) {
        updatedAt = draft.updatedAt
        id = draft.id
    }

    /// Whether this draft lists before `other`.
    func precedes(_ other: TaskDraftCursor) -> Bool {
        updatedAt != other.updatedAt ? updatedAt > other.updatedAt : id.uuidString < other.id.uuidString
    }

    /// As a page cursor (a string): the save time's exact bits and the id.
    public var string: String { "\(updatedAt.timeIntervalSince1970.bitPattern)|\(id.uuidString)" }

    public init?(string: String) {
        let parts = string.split(separator: "|", maxSplits: 1)
        guard parts.count == 2, let bits = UInt64(parts[0]), let id = UUID(uuidString: String(parts[1])) else { return nil }
        updatedAt = Date(timeIntervalSince1970: Double(bitPattern: bits))
        self.id = id
    }
}

/// One page of the drafts list: drafts newest first, and where the next page starts (nil: none).
public struct TaskDraftPage: Sendable {
    public var drafts: [SavedTaskDraft]
    public var next: TaskDraftCursor?

    /// The drafts after `cursor` in `sorted` (newest first), at most `limit`, without `excluding`.
    static func slice(_ sorted: [SavedTaskDraft], after cursor: TaskDraftCursor?, limit: Int, excluding: UUID?) -> TaskDraftPage {
        // The first draft after the cursor, by halves (the list is in that order).
        var index = 0
        if let cursor {
            var high = sorted.endIndex
            while index < high {
                let middle = (index + high) / 2
                if cursor.precedes(TaskDraftCursor(sorted[middle])) { high = middle } else { index = middle + 1 }
            }
        }
        var drafts: [SavedTaskDraft] = []
        while index < sorted.endIndex, drafts.count < max(1, limit) {
            if sorted[index].id != excluding { drafts.append(sorted[index]) }
            index += 1
        }
        let more = sorted[index...].contains { $0.id != excluding }
        return TaskDraftPage(drafts: drafts, next: more ? drafts.last.map(TaskDraftCursor.init) : nil)
    }
}

/// A change to the saved drafts, as it happens (an open drafts list follows them).
public enum TaskDraftChange: Sendable {
    /// Saved, new or again: it lists first.
    case saved(SavedTaskDraft)
    case deleted(Set<UUID>)
}

/// The saved New Task drafts, newest first: the composer saves the one it holds when it is left
/// with something in it, and the drafts list resumes or deletes them. Kept on disk (an index
/// and one file per photo, written off the main actor) or, with no folder, in memory.
///
/// Memory is capped: a store on disk holds at most ``memoryLimit`` drafts (the newest, plus
/// changes not written yet); the drafts list reads the rest from disk a page at a time
/// (``page(after:limit:excluding:)``), so thousands of drafts never sit in memory together.
@MainActor
@Observable
public final class TaskDraftStore {
    /// The newest saved drafts this store holds in memory, newest first: every one for a store
    /// with no folder (or whose index can't be read), else at most ``memoryLimit``.
    public private(set) var drafts: [SavedTaskDraft] = []
    /// Every saved draft, in memory or only on disk.
    public private(set) var count = 0
    /// The index was read (a list opened before shows its rows once it is).
    public private(set) var isLoaded = false

    /// At most this many drafts stay in memory for a store on disk.
    public nonisolated static let memoryLimit = 100

    // No limit on how many are saved: a saved draft is only ever removed by the person (or by
    // starting it), never dropped to make room (review 2026-11-14). The cap is on memory only.

    @ObservationIgnored private let limit: Int
    @ObservationIgnored private let disk: TaskDraftDisk?
    /// Photo bytes by id, for a store with no folder (and as written, until read back).
    @ObservationIgnored private var memoryImages: [String: Data] = [:]
    /// The last disk write: each waits for the one before, so they land in the order made.
    @ObservationIgnored private var writeTail: Task<Void, Never>?
    /// Saves not on disk yet (a write takes them; a failed write leaves them for the next).
    @ObservationIgnored private var unwritten: [UUID: SavedTaskDraft] = [:]
    /// Deletes not on disk yet.
    @ObservationIgnored private var unwrittenDeletes: Set<UUID> = []
    /// The draft last read back from disk to resume it: older than the drafts held, maybe.
    @ObservationIgnored private var resumed: SavedTaskDraft?
    @ObservationIgnored private var listeners: [UUID: AsyncStream<TaskDraftChange>.Continuation] = [:]

    /// `directory` nil keeps the drafts in memory (tests, sample data). `memoryLimit`: drafts
    /// held in memory at most, for a store on disk.
    public init(directory: URL?, memoryLimit: Int = TaskDraftStore.memoryLimit) {
        disk = directory.map(TaskDraftDisk.init)
        limit = max(1, memoryLimit)
        if disk == nil { isLoaded = true }
    }

    /// The index could not be read (not merely absent): nothing is written over it this launch.
    public private(set) var isReadOnly = false

    /// Every draft is in memory: no folder, or an index that can't be read.
    private var holdsAll: Bool { disk == nil || isReadOnly }

    /// Reads the saved drafts' newest ``memoryLimit`` and their count (once; later calls wait for
    /// the first). Writes wait for it too, so a save made before the read never replaces the
    /// drafts on disk.
    public func load() async {
        guard let disk else { return }
        if let loading { return await loading.value }
        let limit = limit
        let task = Task { [weak self] in
            let read = await disk.readHead(limit: limit)
            guard let self else { return }
            switch read {
            case let .head(head, onDisk):
                // A save made before the read wins over its older copy on disk.
                let held = Set(self.drafts.map(\.id)).union(self.unwritten.keys)
                let fresh = head.filter { !held.contains($0.id) && !self.unwrittenDeletes.contains($0.id) }
                self.drafts = (self.drafts + fresh).sorted(by: SavedTaskDraft.newestFirst)
                self.count = onDisk.count + held.subtracting(onDisk).count - self.unwrittenDeletes.intersection(onDisk).count
                self.trim()
            case .unreadable:
                // Kept as it is (and a copy beside it): this launch's drafts stay in memory only.
                self.isReadOnly = true
                self.count = self.drafts.count
            }
            self.isLoaded = true
        }
        loading = task
        await task.value
    }
    @ObservationIgnored private var loading: Task<Void, Never>?

    public func entry(_ id: UUID) -> SavedTaskDraft? {
        if unwrittenDeletes.contains(id) { return nil }
        return unwritten[id] ?? drafts.first { $0.id == id } ?? (resumed?.id == id ? resumed : nil)
    }

    /// Saves `draft` under its id (replacing its earlier copy), newest first. An empty draft is
    /// deleted instead: nothing in it is worth keeping.
    public func save(_ draft: TaskDraft, now: Date = Date()) {
        guard !draft.isEmpty else {
            delete([draft.id])
            return
        }
        let blobs = draft.images.map { TaskImage(id: $0.id, data: $0.data) } + draft.files.map { TaskImage(id: $0.id, data: $0.data) }
        for blob in blobs where memoryImages[blob.id] == nil { memoryImages[blob.id] = blob.data }
        place(SavedTaskDraft(draft, updatedAt: now))
    }

    /// Adds `picks` to the saved draft `id` (another agent of its task was refused), changing
    /// nothing else of it.
    public func addPicks(_ picks: [TaskAgentPick], to id: UUID, now: Date = Date()) {
        guard var entry = self.entry(id) else { return }
        entry.picks += picks.filter { !entry.picks.contains($0) }
        entry.updatedAt = now
        place(entry)
    }

    /// Takes `picks` off the saved draft `id` (their agents started its task), changing nothing
    /// else of it.
    public func removePicks(_ picks: [TaskAgentPick], from id: UUID, now: Date = Date()) {
        guard !picks.isEmpty, var entry = self.entry(id), entry.picks.contains(where: { picks.contains($0) }) else { return }
        entry.picks.removeAll { picks.contains($0) }
        entry.updatedAt = now
        place(entry)
    }

    /// Puts `entry` in its place (newest first), to be written, and tells an open list.
    private func place(_ saved: SavedTaskDraft) {
        let isNew = self.entry(saved.id) == nil
        drafts.removeAll { $0.id == saved.id }
        drafts.insert(saved, at: drafts.firstIndex { SavedTaskDraft.newestFirst(saved, $0) } ?? drafts.endIndex)
        if resumed?.id == saved.id { resumed = saved }
        if holdsAll {
            count = drafts.count
        } else {
            if isNew { count += 1 }
            unwritten[saved.id] = saved
            unwrittenDeletes.remove(saved.id)
        }
        trim()
        send(.saved(saved))
        persist()
    }

    /// The last write of the index failed (the drafts on disk are older than these).
    public private(set) var lastWriteFailed = false

    public func delete(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        let here = ids.filter { self.entry($0) != nil }
        // A store on disk may have a draft only there (past the ones held): its write finds out,
        // and writes nothing when the index has none of them. With nothing to delete, still
        // written when the last write failed (Start waits on it).
        guard !here.isEmpty || !holdsAll || lastWriteFailed else { return }
        drafts.removeAll { ids.contains($0.id) }
        if let resumed, ids.contains(resumed.id) { self.resumed = nil }
        if holdsAll {
            count = drafts.count
        } else {
            for id in ids {
                unwritten[id] = nil
                unwrittenDeletes.insert(id)
            }
            count = max(0, count - here.count)
        }
        send(.deleted(ids))
        persist(mustWrite: !here.isEmpty || lastWriteFailed)
    }

    /// The draft with its photos, to put back in the composer; nil when it is gone.
    public func draft(_ id: UUID) async -> TaskDraft? {
        var found = self.entry(id)
        if found == nil, !holdsAll, let disk, !unwrittenDeletes.contains(id) {
            await flush()
            found = await disk.entry(id)
            // Deleted while it was read.
            if unwrittenDeletes.contains(id) { found = nil }
            if let found { resumed = found }
        }
        guard let entry = found else { return nil }
        var images: [TaskImage] = []
        for imageID in entry.imageIDs {
            if let data = memoryImages[imageID] {
                images.append(TaskImage(id: imageID, data: data))
            } else if let data = await disk?.readImage(imageID) {
                images.append(TaskImage(id: imageID, data: data))
            }
        }
        var files: [TaskFile] = []
        for file in entry.files {
            if let data = memoryImages[file.id] {
                files.append(TaskFile(id: file.id, name: file.name, data: data))
            } else if let data = await disk?.readImage(file.id) {
                files.append(TaskFile(id: file.id, name: file.name, data: data))
            }
        }
        return TaskDraft(id: entry.id, prompt: entry.prompt, images: images, files: files, picks: entry.picks, macID: entry.macID,
                         directory: entry.directory, name: entry.name, launch: entry.launch)
    }

    // MARK: The drafts list

    /// The drafts after `cursor` (nil: the newest), at most `limit`, without `excluding` (the one
    /// the composer holds). A store on disk reads the page from disk after the writes made so far.
    public func page(after cursor: TaskDraftCursor?, limit: Int, excluding: UUID? = nil) async -> TaskDraftPage {
        await load()
        if !holdsAll {
            await flush()
        }
        guard let disk, !holdsAll else {
            return TaskDraftPage.slice(drafts, after: cursor, limit: limit, excluding: excluding)
        }
        // Writes that failed are still here: the page shows them as they are.
        return await disk.page(after: cursor, limit: limit, upserts: Array(unwritten.values), deletes: unwrittenDeletes,
                               excluding: excluding)
    }

    /// The first page from the drafts held in memory, without reading the disk, so the drafts
    /// list draws its rows in its first frame: the newest `limit` without `excluding`, and a
    /// cursor when more may follow (read with ``page(after:limit:excluding:)``). Nil before the
    /// index is read, or when every draft held was deleted and the next are only on disk.
    public func firstPageNow(limit: Int, excluding: UUID? = nil) -> TaskDraftPage? {
        guard isLoaded else { return nil }
        let others = drafts.filter { $0.id != excluding }
        let page = Array(others.prefix(max(1, limit)))
        // The drafts held are the newest of them all: more follow past the page, or on disk.
        let more = others.count > page.count || !(holdsAll || drafts.count >= count)
        if more, page.isEmpty { return nil }
        return TaskDraftPage(drafts: page, next: more ? page.last.map { TaskDraftCursor($0) } : nil)
    }

    /// The changes to the drafts from now on, until the caller stops reading.
    public func changes() -> AsyncStream<TaskDraftChange> {
        let (stream, continuation) = AsyncStream.makeStream(of: TaskDraftChange.self)
        let key = UUID()
        listeners[key] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in self?.listeners[key] = nil }
        }
        return stream
    }

    private func send(_ change: TaskDraftChange) {
        for listener in listeners.values { listener.yield(change) }
    }

    /// Keeps the newest ``memoryLimit`` drafts in memory; the rest are on disk (or waiting in
    /// `unwritten` for their write).
    private func trim() {
        guard !holdsAll, drafts.count > limit else { return }
        drafts.removeLast(drafts.count - limit)
    }

    // MARK: Writing

    /// Writes the changes not on disk yet and the photos they name, then removes the photo files
    /// no draft names. In memory: drops the bytes no draft names. `mustWrite` false: a delete of
    /// drafts this store doesn't hold writes only when the index has one of them.
    private func persist(mustWrite: Bool = true) {
        let kept = Set(drafts.flatMap(\.blobIDs)).union(unwritten.values.flatMap(\.blobIDs))
        memoryImages = memoryImages.filter { kept.contains($0.key) }
        guard let disk, !isReadOnly else { return }
        let previous = writeTail
        writeTail = Task { [weak self] in
            await previous?.value
            // Never before the first read: it says whether the index can be written over.
            await self?.load()
            guard let self, !self.isReadOnly else { return }
            // Every change made so far (a failed write's included), and the bytes still to write.
            let upserts = self.unwritten
            let deletes = self.unwrittenDeletes
            let images = self.memoryImages.map { TaskImage(id: $0.key, data: $0.value) }
            let result = await disk.apply(upserts: Array(upserts.values), deletes: deletes, images: images,
                                          mustWrite: mustWrite || self.lastWriteFailed)
            switch result {
            case .written(let total):
                self.lastWriteFailed = false
                for (id, value) in upserts where self.unwritten[id] == value { self.unwritten[id] = nil }
                self.unwrittenDeletes.subtract(deletes)
                // The bytes leave memory only once they are on disk.
                for image in images { self.memoryImages[image.id] = nil }
                if self.unwritten.isEmpty, self.unwrittenDeletes.isEmpty { self.count = total }
            case .failed:
                // The changes and their bytes stay, and the next write tries them again.
                self.lastWriteFailed = true
            case .unreadable:
                // The index turned unreadable: never written over (as at launch).
                self.isReadOnly = true
            }
        }
    }

    /// Waits until every save and delete made so far is on disk.
    public func flush() async {
        await writeTail?.value
    }

    /// Drafts in memory now (the cap's tests): held, waiting for their write, and resumed.
    public var draftsInMemory: Int {
        Set(drafts.map(\.id)).union(unwritten.keys).union([resumed?.id].compactMap(\.self)).count
    }

    #if DEBUG
    /// A folder whose index holds `count` sample drafts (the drafts list's captures and memory
    /// checks with thousands of drafts), written at once.
    public static func sampleFolder(drafts count: Int) -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("task-drafts-sample-\(count)", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let now = Date()
        let drafts: [SavedTaskDraft] = (0..<count).map { (index: Int) -> SavedTaskDraft in
            let number: Int = count - index
            let prompt: String = "Sample task \(number): tidy the build scripts and rerun the suite"
            let harness: String = index % 2 == 0 ? "claude" : "codex"
            let picks: [TaskAgentPick] = [TaskAgentPick(harness: harness)]
            let draft = TaskDraft(prompt: prompt, picks: picks, macID: "mac-studio", directory: "~/Development/cmux")
            let secondsAgo: Double = Double(index + 1) * -60
            return SavedTaskDraft(draft, updatedAt: now.addingTimeInterval(secondsAgo))
        }
        try? JSONEncoder().encode(drafts).write(to: folder.appendingPathComponent("index.json"))
        return folder
    }
    #endif
}

/// The drafts folder: `index.json` and `images/<id>`. One actor, so writes happen in order and
/// never on the main actor. The index is read whole for each read and write and dropped after:
/// only the store's capped drafts stay in memory.
actor TaskDraftDisk {
    let root: URL
    private var images: URL { root.appendingPathComponent("images", isDirectory: true) }
    private var index: URL { root.appendingPathComponent("index.json") }

    init(_ root: URL) {
        self.root = root
    }

    enum IndexRead {
        case drafts([SavedTaskDraft])
        /// The file is there but can't be read (locked, or not an array): left as it is, with a copy.
        case unreadable
    }

    enum HeadRead {
        /// The newest drafts, and every draft's id (the store counts them; then they go).
        case head([SavedTaskDraft], ids: Set<UUID>)
        case unreadable
    }

    enum WriteResult {
        /// Written (or nothing to write); how many drafts the index holds now.
        case written(Int)
        case failed
        case unreadable
    }

    /// The saved drafts: none when there is no index yet; each entry decoded on its own, so one
    /// bad entry costs only itself.
    func readIndex() -> IndexRead {
        guard FileManager.default.fileExists(atPath: index.path) else { return .drafts([]) }
        guard let data = try? Data(contentsOf: index),
              let entries = try? JSONDecoder().decode([LenientEntry].self, from: data) else {
            try? FileManager.default.copyItem(at: index, to: root.appendingPathComponent("index.unreadable.json"))
            return .unreadable
        }
        return .drafts(entries.compactMap(\.draft))
    }

    /// One entry of the index: the draft, or nil when it doesn't decode.
    struct LenientEntry: Decodable {
        let draft: SavedTaskDraft?
        init(from decoder: any Decoder) throws { draft = try? SavedTaskDraft(from: decoder) }
    }

    /// The newest `limit` drafts and every draft's id, for the store's first read.
    func readHead(limit: Int) -> HeadRead {
        guard case .drafts(let all) = readIndex() else { return .unreadable }
        let sorted = all.sorted(by: SavedTaskDraft.newestFirst)
        return .head(Array(sorted.prefix(limit)), ids: Set(sorted.map(\.id)))
    }

    /// One draft, read back to resume it.
    func entry(_ id: UUID) -> SavedTaskDraft? {
        guard case .drafts(let all) = readIndex() else { return nil }
        return all.first { $0.id == id }
    }

    /// A page of the drafts list, with changes not written yet laid over the index.
    func page(after cursor: TaskDraftCursor?, limit: Int, upserts: [SavedTaskDraft], deletes: Set<UUID>,
              excluding: UUID?) -> TaskDraftPage {
        guard case .drafts(let all) = readIndex() else { return TaskDraftPage(drafts: [], next: nil) }
        return TaskDraftPage.slice(Self.merge(all, upserts: upserts, deletes: deletes), after: cursor, limit: limit, excluding: excluding)
    }

    static func merge(_ all: [SavedTaskDraft], upserts: [SavedTaskDraft], deletes: Set<UUID>) -> [SavedTaskDraft] {
        let replaced = Set(upserts.map(\.id)).union(deletes)
        return (all.filter { !replaced.contains($0.id) } + upserts.filter { !deletes.contains($0.id) })
            .sorted(by: SavedTaskDraft.newestFirst)
    }

    func readImage(_ id: String) -> Data? {
        guard Self.isSafeName(id) else { return nil }
        return try? Data(contentsOf: images.appendingPathComponent(id))
    }

    /// Lays `upserts` and `deletes` over the index on disk and writes it, with the photos the
    /// result names that aren't on disk yet, then removes the photo files it doesn't name. With
    /// `mustWrite` false and nothing changing, writes nothing.
    func apply(upserts: [SavedTaskDraft], deletes: Set<UUID>, images new: [TaskImage], mustWrite: Bool) -> WriteResult {
        guard case .drafts(let all) = readIndex() else { return .unreadable }
        let ids = Set(all.map(\.id))
        let changes = !upserts.isEmpty || !deletes.isDisjoint(with: ids)
        let merged = Self.merge(all, upserts: upserts, deletes: deletes)
        guard changes || mustWrite else { return .written(merged.count) }
        let kept = Set(merged.flatMap(\.blobIDs))
        return write(index: merged, images: new.filter { kept.contains($0.id) }, keeping: kept) ? .written(merged.count) : .failed
    }

    /// Whether the index was written.
    @discardableResult
    func write(index drafts: [SavedTaskDraft], images new: [TaskImage], keeping kept: Set<String>) -> Bool {
        let files = FileManager.default
        try? files.createDirectory(at: images, withIntermediateDirectories: true)
        // A file already written keeps its bytes (a draft's photos don't change under its id).
        // Protected until first unlock: a save made as the phone locks still lands.
        for image in new where Self.isSafeName(image.id) {
            let file = images.appendingPathComponent(image.id)
            if files.fileExists(atPath: file.path) { continue }
            // An index never names bytes that aren't on disk: a failed photo or file write
            // leaves the old index (and the bytes in memory) for the next write.
            guard (try? image.data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil else {
                return false
            }
        }
        guard let data = try? JSONEncoder().encode(drafts),
              (try? data.write(to: index, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil else {
            // The old index stands, so the files it names stay too.
            return false
        }
        for name in (try? files.contentsOfDirectory(atPath: images.path)) ?? [] where !kept.contains(name) {
            try? files.removeItem(at: images.appendingPathComponent(name))
        }
        return true
    }

    /// A photo id is a file name: letters, digits and dashes only (never a path).
    static func isSafeName(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
    }
}
