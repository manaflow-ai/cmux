import CmuxNextBookmarks; import CmuxNextBrowser; import CmuxNextCompat; import CmuxNextWakeups; import Foundation; import os

/// Chromium's bookmark models follow cmux's trees: the chrome.bookmarks bridge
/// (plans/cmux-next/bookmarks.md section 4). A Chromium store asks for its
/// first sync when its model loads; every change of a profile's tree syncs
/// each store of that profile; an extension's change in Chromium is applied to
/// cmux's tree as an ordinary operation, so the sync that follows finds
/// nothing to change. cmux wins: a change cmux refuses is undone in Chromium
/// by syncing the store again. Ids: `bm_<32 hex>` in cmux is that UUID in
/// Chromium; the roots are `bar` and `other` on both sides.
///
/// Syncs are debounced per store, and each event from a store pushes its
/// sync back: Chromium's events are posted, so a sync sent while an
/// extension's later change is still queued would undo that change. A store
/// whose cmux tree is not loaded yet waits, and is synced once it is.
final class BookmarkChromiumSync {
    static let settle: Duration = .milliseconds(400)
    /// Weak: the service owns this sync; after it is gone every entry point returns.
    private weak var service: BookmarkService?
    private let bridge = CEFBookmarkBridge.shared, logger = Logger(subsystem: "com.cmuxterm.app.next", category: "bookmarks")
    /// Store to its cmux profile, for stores whose sync waits for the tree to load.
    private var waiting: [String: String] = [:], scheduled: [String: DemandTimer] = [:], homeObservation: Task<Void, Never>?

    init(service: BookmarkService) {
        self.service = service
        bridge.onEvent = { [weak self] profile, store, event in
            self?.handle(event, profile: BrowserProfileRecord.wireID(for: profile), store: store)
        }
        // task-owner: lives as long as the service; event-driven (Observation).
        // The file becomes the truth once the home daemon answered or gave
        // up; a reconnect lets a failed read start again.
        let home = service.services.machines.local
        homeObservation = Task { [weak self] in
            for await _ in ObservationStream({ "\(home.store.identity != nil) \(home.startup) \(home.store.connectionState)" }) {
                guard let self else { return }
                retryWaiting()
            }
        }
    }

    /// `profiles` changed in cmux (`BookmarkService.changed`).
    func treesChanged(_ profiles: Set<String>) {
        for (engine, stores) in bridge.stores {
            let profile = BrowserProfileRecord.wireID(for: engine)
            guard profiles.contains(profile) else { continue }
            for store in stores { schedule(store, profile: profile) }
        }
        retryWaiting()
    }

    /// Syncs the waiting stores whose tree is loaded; reading the others
    /// starts their fetch again when one failed or found no connection.
    private func retryWaiting() {
        guard let service else { return }
        for (store, profile) in waiting { if service.isLoaded(profile) { schedule(store, profile: profile) } else { _ = service.tree(profile) } }
    }

    private func handle(_ event: CEFBookmarkEvent, profile: String, store: String) {
        guard let service else { return }
        // Chromium is still changing this store: its sync waits until it settles.
        defer { schedule(store, profile: profile) }
        // Before cmux's tree is loaded a change would land on an empty
        // placeholder; the sync after the load wins instead (cmux wins at start).
        guard service.isLoaded(profile) else { waiting[store] = profile; _ = service.tree(profile); return }
        do {
            var operations: [BookmarkOperation] = []
            switch event {
            case .loaded, .reset: break
            case .added(let nodes):
                let tree = service.tree(profile)
                for node in nodes where tree.node(Self.cmuxID(node.id)) == nil { try operations.append(Self.create(node)) }
            case .changed(let id, let title, let url):
                let parsed = url.flatMap(URL.init(string:))
                guard (url == nil) == (parsed == nil) else { throw BookmarkChromiumSyncError.badURL }
                operations.append(.update(id: Self.cmuxID(id), title: title, url: parsed))
            case .moved(let id, let parent, let index): operations.append(.move(id: Self.cmuxID(id), parent: Self.cmuxID(parent), index: index))
            case .removed(let id):
                let id = Self.cmuxID(id); if service.tree(profile).node(id) != nil { operations.append(.delete(id: id)) }
            case .reordered(let parent, let children):
                let p = Self.cmuxID(parent)
                operations = children.enumerated().map { .move(id: Self.cmuxID($1), parent: p, index: $0) }
            }
            // One bookmarks_apply call per event. An extension's bookmark is not the star's folder.
            let lastFolder = service.lastFolder[profile]
            defer { service.lastFolder[profile] = lastFolder }
            for case .failure(let error) in try service.apply(operations, profile: profile) { throw error }
        } catch {
            // The deferred sync puts cmux's tree back in Chromium.
            logger.error("chrome.bookmarks change refused: \(String(describing: error), privacy: .public)")
        }
    }

    private static func create(_ node: CEFBookmarkNode) throws -> BookmarkOperation {
        let id = cmuxID(node.id), parent = cmuxID(node.parent)
        let created = node.addedMs.map { Date(timeIntervalSince1970: $0 / 1000) } ?? Date()
        if node.isFolder { return .create(.folder(node.title, in: parent, id: id, created: created), index: node.index) }
        guard let url = node.url.flatMap(URL.init(string:)) else { throw BookmarkChromiumSyncError.badURL }
        return .create(.bookmark(node.title, url: url, in: parent, id: id, created: created), index: node.index)
    }

    /// Syncs `store` once its events have settled for `settle`; a later
    /// call starts the wait again.
    private func schedule(_ store: String, profile: String) {
        // One debounce per store: a later schedule replaces the pending deadline.
        let timer = scheduled[store] ?? DemandTimer(owner: "BookmarkChromiumSync.settle")
        scheduled[store] = timer
        timer.schedule(after: Self.settle) { @MainActor [weak self] in self?.sync(store, profile: profile) }
    }

    /// Syncs once cmux's tree of `profile` is loaded: a sync before would
    /// empty Chromium's model. Reading the tree starts its fetch, whose
    /// `changed` comes back here.
    private func sync(_ store: String, profile: String) {
        guard let service else { return }
        guard service.isLoaded(profile) else { waiting[store] = profile; _ = service.tree(profile); return }
        waiting[store] = nil
        if bridge.sync(store: store, treeJSON: Self.json(service.tree(profile))) < 0 {
            logger.error("chrome.bookmarks sync refused for a store of \(profile, privacy: .public)")
        }
    }

    /// {"nodes": [...]} in the tree's preorder.
    static func json(_ tree: BookmarkTree) -> String { tree.chromiumSyncJSON() }

    /// `bm_<32 hex>` as a lowercase UUID; roots unchanged.
    static func chromiumID(_ id: String) -> String { BookmarkTree.chromiumID(id) }

    /// A Chromium UUID as `bm_<32 hex>`; roots unchanged.
    static func cmuxID(_ id: String) -> String {
        guard !BookmarkRoot.isRoot(id) else { return id }
        var copy = id
        let fast: String? = copy.withUTF8 { bytes in
            let count = bytes.count; var outLen = 0
            for i in 0..<count { let b = bytes[i]; if (b & 0x80) != 0 { return nil }; if b != 0x2D { outLen &+= 1 } }
            return String(unsafeUninitializedCapacity: 3 &+ outLen) { buf in
                buf[0] = 0x62; buf[1] = 0x6D; buf[2] = 0x5F; var out = 3
                for i in 0..<count { let b = bytes[i]; if b == 0x2D { continue }; buf[out] = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b; out &+= 1 }
                return out
            }
        }
        return fast ?? ("bm_" + id.replacingOccurrences(of: "-", with: "").lowercased())
    }
}

enum BookmarkChromiumSyncError: Error { case badURL }
