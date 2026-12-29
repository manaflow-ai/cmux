import CmuxEgress
import CmuxNextCompat
public import Foundation

extension WebUpdater {
    /// The channel's pointer when it changed since the last taken or refused one, verified, and
    /// its ETag (stored once the outcome lasts, so a failed download is tried again); nil when
    /// unchanged.
    func newPointer() async throws -> (WebUpdatePointer, String?)? {
        let channel = channel
        var request = URLRequest(url: base.appending(path: "ota/\(channel.rawValue).json"))
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await fetch(request)
        } catch {
            throw WebUpdateRefusal.transfer(error.localizedDescription)
        }
        let http = response as? HTTPURLResponse
        if http?.statusCode == 304 { return nil }
        // No pointer yet (the nightly channel before its first publish): nothing to take.
        if http?.statusCode == 404 { return nil }
        guard http?.statusCode == 200 else { throw WebUpdateRefusal.transfer("pointer status \(http?.statusCode ?? 0)") }
        let tag = http?.value(forHTTPHeaderField: "ETag")
        // Never cache an ETag from a refused/unverified response: an attacker could pre-poison
        // the ETag with a future legitimate ETag and freeze updates via 304 Not Modified.
        let pointer = try await Self.verifyPointerOffMain(data, keys: keys, channel: channel.rawValue)
        return (pointer, tag)
    }

    /// Runs ML-DSA-87 verification, ratchet disk sync, and `gethostuuid` off `@MainActor`.
    @concurrent
    private nonisolated static func verifyPointerOffMain(
        _ data: Data,
        keys: WebUpdateKeys,
        channel: String
    ) async throws(WebUpdateRefusal) -> WebUpdatePointer {
        try WebUpdatePointer.verified(data, keys: keys, channel: channel)
    }

    /// Throws unless `pointer` suits this app and is newer than what it serves.
    func take(_ pointer: WebUpdatePointer) throws(WebUpdateRefusal) {
        guard pointer.abi == app.abi else { throw .abiMismatch(update: pointer.abi, app: app.abi) }
        guard pointer.key != state.active?.key, pointer.committedAt > max(state.floor, app.webBuiltAt) else { throw .notNewer }
    }

    /// Serves the update before the active one (the bundled web when there is none) from the next
    /// safe point. A rolled-back update is not taken again; the next newer one is. Refused
    /// (``Busy``) while a check runs; a check started meanwhile waits for it.
    public func rollBack() async throws {
        try await enqueue { [self] in
            guard state.active != nil else { return }
            guard phase != .checking, phase != .downloading else { throw Busy() }
            try await serve(state.previous, refusingActive: true)
        }.value
    }

    /// Runs `body` once the state write queued before it ends.
    func enqueue(_ body: @escaping @MainActor () async throws -> Void) -> Task<Void, any Error> {
        let before = writing
        // task-owner: one state write; it ends by itself
        let task = Task { @MainActor in
            await before?.value
            try await body()
        }
        // task-owner: the queue's handle on that write; it ends with it
        writing = Task { _ = try? await task.value }
        return task
    }

    /// Serves `pointer`'s kept update (nil: the bundled web) from the next safe point; with
    /// `refusingActive`, the active one is never taken again (a roll back).
    func serve(_ pointer: WebUpdatePointer?, refusingActive: Bool) async throws {
        var next = state
        next.active = pointer
        next.previous = nil
        if refusingActive, let active = state.active { next.floor = max(next.floor, active.committedAt) }
        try await Self.save(next, store: store, served: served())
        state = next
        onReady(pointer.map { store.tree(for: $0.key).root }, pointer)
    }

    @concurrent nonisolated static func save(_ state: WebUpdateState, store: WebUpdateStore, served: [URL] = []) async throws {
        try store.write(state)
        store.prune(keeping: state.keptKeys.union(served.map(\.lastPathComponent)))
    }

    /// Removes the kept trees nothing serves or may serve; the app calls it after a safe point.
    public func pruneUnused() async {
        // A check in flight may be unpacking into staging or keeping a tree it has not saved
        // yet; its own save prunes.
        guard phase != .checking, phase != .downloading else { return }
        let store = store, keys = state.keptKeys.union(served().map(\.lastPathComponent))
        await Self.prune(store, keeping: keys)
    }

    @concurrent nonisolated static func prune(_ store: WebUpdateStore, keeping keys: Set<String>) async {
        store.prune(keeping: keys)
    }

    @concurrent nonisolated static func removeLeftoverStaging(_ store: WebUpdateStore) async {
        store.removeLeftoverStaging()
    }

    /// One `cas/1` fetch: the pointer's manifest and pack under `base`, the trees already on disk
    /// to reuse chunks from, a chunk store for this fetch only, and the folder to assemble into
    /// (which does not exist yet).
    nonisolated public struct CasRequest: Sendable, Equatable {
        public var manifest: String
        public var pack: String
        public var base: URL
        public var have: [URL]
        public var chunks: URL
        public var out: URL
        public var allowsConstrained: Bool
        public var allowsExpensive: Bool
    }

    /// What `cmux app web-cas fetch` reported (its one JSON line).
    nonisolated public struct CasReport: Sendable, Equatable, Decodable {
        public var treeBytes: Int
        public var chunks: Int
        public var reused: Int
        public var ranges: Int
        public var rangeBytes: Int
        public var metaBytes: Int

        nonisolated enum CodingKeys: String, CodingKey {
            case chunks, reused, ranges
            case treeBytes = "tree_bytes", rangeBytes = "range_bytes", metaBytes = "meta_bytes"
        }

        public init(treeBytes: Int, chunks: Int, reused: Int, ranges: Int, rangeBytes: Int, metaBytes: Int) {
            self.treeBytes = treeBytes
            self.chunks = chunks
            self.reused = reused
            self.ranges = ranges
            self.rangeBytes = rangeBytes
            self.metaBytes = metaBytes
        }

        /// The last line of the CLI's output, when it is the report.
        public static func parse(_ output: Data) -> CasReport? {
            guard let line = String(decoding: output, as: UTF8.self).split(whereSeparator: \.isNewline).last else { return nil }
            return try? JSONCoders.decode(CasReport.self, from: Data(line.utf8))
        }
    }

    /// Runs one fetch: the report, or why it did not finish (the archive is taken then).
    public typealias CasFetch = @Sendable (CasRequest) async -> Result<CasReport, CasMiss>

    nonisolated public struct CasMiss: Error, Sendable, Equatable {
        public var reason: String
        public init(_ reason: String) { self.reason = reason }
    }

    /// How a new update's tree came: by `cas/1` (with its report), or the archive (and why `cas/1`
    /// was not used, when it was tried).
    nonisolated public struct FetchOutcome: Sendable, Equatable {
        nonisolated public enum By: String, Sendable { case cas, archive }
        public var key: String
        public var by: By
        public var cas: CasReport?
        public var casMiss: String?
        public var archiveBytes: Int
    }

    /// How a cas/1 attempt ended: a tree, a miss (the archive is fetched; recorded in ``lastFetch``
    /// only once the archive is installed), or none tried.
    enum CasAttempt { case tree(URL), miss(String), none }

    /// The tree of `pointer` by `cas/1`, kept as `trees/<key>`, or why not.
    func treeByCas(_ pointer: WebUpdatePointer) async -> CasAttempt {
        guard let casFetch, let cas = pointer.cas, let casBase = pointer.casBase(base: base) else { return .none }
        let casStore = store
        let held = [state.active, state.previous].compactMap { $0 }.filter { $0.key != pointer.key }
        let have = await Self.existingTrees(held.map { casStore.tree(for: $0.key).root })
        let staging = casStore.casStaging()
        let out = staging.tree, chunks = staging.chunks
        let request = CasRequest(manifest: cas.manifest, pack: cas.pack, base: casBase, have: have, chunks: chunks, out: out,
                                 allowsConstrained: allowsConstrained, allowsExpensive: allowsExpensive)
        let report: CasReport
        switch await casFetch(request) {
        case .success(let got): report = got
        case .failure(let failure):
            await Self.removeStaging([out, chunks])
            return .miss(failure.reason)
        }
        await Self.removeStaging([chunks])
        do {
            let tree = try await casStore.install(tree: out, pointer: pointer)
            lastFetch = FetchOutcome(key: pointer.key, by: .cas, cas: report, archiveBytes: pointer.size)
            return .tree(tree)
        } catch {
            return .miss("tree: \(error)")
        }
    }

    @concurrent nonisolated static func removeStaging(_ folders: [URL]) async {
        for folder in folders { try? FileManager.checked.removeItem(at: folder) }
    }

    @concurrent nonisolated static func existingTrees(_ trees: [URL]) async -> [URL] {
        trees.filter { FileManager.checked.fileExists(atPath: $0.path) }
    }

    /// Whether an install refusal is about the published archive itself (so trying again cannot
    /// help), not this machine (a full disk, an unreadable file).
    static func isLasting(_ refusal: WebUpdateRefusal) -> Bool {
        guard case .integrity(let what) = refusal else { return false }
        return ["archive digest", "tree digest", "tree abi", "archive too large", "link ", "special file "].contains { what.hasPrefix($0) }
    }

    static func isAppTooOld(_ refusal: WebUpdateRefusal) -> Bool {
        if case .abiMismatch = refusal { return true }
        return false
    }

    /// A refusal after which the app keeps serving what it has with nothing wrong: nothing newer,
    /// the switch file, an app too old for the update, a staged rollout not at this Mac yet.
    static func keepsServing(_ refusal: WebUpdateRefusal) -> Bool {
        switch refusal {
        case .notNewer, .refusedBySwitchFile, .staged: true
        default: isAppTooOld(refusal)
        }
    }

    /// Downloads to a temporary file the caller removes.
    @concurrent public nonisolated static func downloadToFile(_ request: URLRequest) async throws -> URL {
        let (file, response) = try await CmuxEgress.shared(site: "CmuxNextUpdater.WebUpdater").download(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            try? FileManager.default.removeItem(at: file)
            throw WebUpdateRefusal.transfer("archive status \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        let kept = FileManager.default.temporaryDirectory.appending(path: "cmux-web-update-\(UUID().uuidString).tar.gz")
        try FileManager.default.moveItem(at: file, to: kept)
        return kept
    }
}
