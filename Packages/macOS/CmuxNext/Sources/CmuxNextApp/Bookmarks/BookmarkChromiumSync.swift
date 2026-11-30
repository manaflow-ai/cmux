import CmuxNextBookmarks
import CmuxNextBrowser
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextWindowRules
import Foundation
import os
import CmuxNextWakeups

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
    private let bridge = CEFBookmarkBridge.shared
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "bookmarks")
    /// Store to its cmux profile, for stores whose sync waits for the tree to load.
    private var waiting: [String: String] = [:]
    private var scheduled: [String: DemandTimer] = [:]
    private var homeObservation: Task<Void, Never>?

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
        for (store, profile) in waiting {
            if service.isLoaded(profile) { schedule(store, profile: profile) } else { _ = service.tree(profile) }
        }
    }

    private func handle(_ event: String, profile: String, store: String) {
        guard let service else { return }
        // Chromium is still changing this store: its sync waits until it settles.
        defer { schedule(store, profile: profile) }
        // Before cmux's tree is loaded a change would land on an empty
        // placeholder; the sync after the load wins instead (cmux wins at start).
        guard service.isLoaded(profile) else {
            waiting[store] = profile
            _ = service.tree(profile)
            return
        }
        do {
            // The event's cmux ops are cmux-bookmarks-core's (`bookmarks_chromium`).
            let event = try JSONDecoder().decode(JSONValue.self, from: Data(event.utf8))
            let operations = try (Self.ask(service.tree(profile), event: event)?.ops ?? []).map(\.operation)
            // One bookmarks_apply call per event. An extension's bookmark is not the star's folder.
            let lastFolder = service.lastFolder[profile]
            defer { service.lastFolder[profile] = lastFolder }
            for case .failure(let error) in try service.apply(operations, profile: profile) { throw error }
        } catch {
            // The deferred sync puts cmux's tree back in Chromium.
            logger.error("chrome.bookmarks change refused: \(String(describing: error), privacy: .public)")
        }
    }

    /// Syncs `store` once its events have settled for `settle`; a later
    /// call starts the wait again.
    private func schedule(_ store: String, profile: String) {
        // One debounce per store: a later schedule replaces the pending deadline.
        let timer = scheduled[store] ?? DemandTimer(owner: "BookmarkChromiumSync.settle")
        scheduled[store] = timer
        timer.schedule(after: Self.settle) { @MainActor [weak self] in
            self?.sync(store, profile: profile)
        }
    }

    /// Syncs once cmux's tree of `profile` is loaded: a sync before would
    /// empty Chromium's model. Reading the tree starts its fetch, whose
    /// `changed` comes back here.
    private func sync(_ store: String, profile: String) {
        guard let service else { return }
        guard service.isLoaded(profile) else {
            waiting[store] = profile
            _ = service.tree(profile)
            return
        }
        waiting[store] = nil
        // No answer (an FFI pin without the op) sends nothing: an empty tree would empty Chromium's model.
        guard let json = Self.json(service.tree(profile)) else { return }
        if bridge.sync(store: store, treeJSON: json) < 0 {
            logger.error("chrome.bookmarks sync refused for a store of \(profile, privacy: .public)")
        }
    }

    /// {"nodes": [...]} in the tree's preorder, Chromium's ids (`bookmarks_chromium`).
    static func json(_ tree: BookmarkTree) -> String? {
        ask(tree, event: nil)?.chromiumTree
    }

    private static func ask(_ tree: BookmarkTree, event: JSONValue?) -> ChromiumReply? {
        let request = ChromiumRequest(tree: tree.ordered, event: event, nowMs: BookmarkTime.ms(Date()))
        return WindowRules().call("bookmarks_chromium", request, as: ChromiumReply.self)
    }
}

private nonisolated struct ChromiumRequest: Encodable {
    var tree: [BookmarkNode]
    var event: JSONValue?
    var nowMs: Int64

    enum CodingKeys: String, CodingKey {
        case tree, event, nowMs = "now_ms"
    }
}

private nonisolated struct ChromiumReply: Decodable {
    /// One cmux op of a Chromium event.
    nonisolated struct Op: Decodable {
        var op: String
        var id: String
        var node: BookmarkNode?
        var parent: String?
        var index: Int?
        var title: String?
        var url: String?

        var operation: BookmarkOperation {
            get throws {
                switch op {
                case "create":
                    guard let node, node.isFolder || node.url != nil else { throw BookmarkChromiumSyncError.badURL }
                    return .create(node, index: index)
                case "update":
                    let parsed = url.flatMap(URL.init(string:))
                    guard (url == nil) == (parsed == nil) else { throw BookmarkChromiumSyncError.badURL }
                    return .update(id: id, title: title, url: parsed)
                case "move": return .move(id: id, parent: parent ?? "", index: index ?? 0)
                default: return .delete(id: id)
                }
            }
        }
    }

    var chromiumTree: String
    var ops: [Op]

    enum CodingKeys: String, CodingKey {
        case chromiumTree = "chromium_tree", ops
    }
}

nonisolated enum BookmarkChromiumSyncError: Error {
    case badURL
}
