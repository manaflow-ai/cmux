public import Foundation

/// The chrome.bookmarks bridge (plans/cmux-next/bookmarks.md section 4; fork
/// API 22). cmux owns the bookmark tree; Chromium's model of every persistent
/// Chromium profile caches it, so extensions see cmux's bookmarks and their
/// changes reach cmux. One cmux profile can have several Chromium stores (its
/// own and remote-localhost ones, `CEFProfileStorage`); each is synced alone.
/// Nodes carry Chromium ids (lowercase UUIDs); the roots are `bar` and `other`.
public final class CEFBookmarkBridge {
    public static let shared = CEFBookmarkBridge()

    /// A store's Chromium event (its `cmux_bookmarks_observe` JSON, read by cmux-bookmarks-core's
    /// `bookmarks_chromium`), for the cmux profile the store belongs to. `loaded` and `reset` ask for
    /// `sync(store:treeJSON:)`.
    public var onEvent: ((_ profile: BrowserProfileID, _ store: String, _ event: String) -> Void)?

    /// Stores that reported, per cmux profile.
    public private(set) var stores: [BrowserProfileID: Set<String>] = [:]

    func arrived(json: String, cachePath: String) {
        guard let profile = Self.profile(ofCachePath: cachePath) else { return }
        stores[profile, default: []].insert(cachePath)
        onEvent?(profile, cachePath, json)
    }

    /// Makes the store's Chromium tree equal to `treeJSON` ({"nodes": [...]},
    /// pre-order). 1 applied; 0 not loaded yet (`.loaded` follows); -1 refused,
    /// also when Chromium is not running or has no bridge.
    @discardableResult
    public func sync(store: String, treeJSON: String) -> Int32 {
        let runtime = CEFRuntime.shared
        guard let shim = runtime.shim, runtime.state == .ready else { return -1 }
        let result = shim.bookmarksSync(store, treeJSON)
        if result < 0 { forget(store) }
        return result
    }

    private func forget(_ store: String) {
        for profile in stores.keys { stores[profile]?.remove(store) }
    }

    /// `<root>/Profile-<uuid>` or `<root>/Profile-<uuid>-m-<machine>`.
    static func profile(ofCachePath path: String) -> BrowserProfileID? {
        let name = URL(filePath: path).lastPathComponent
        guard name.hasPrefix("Profile-") else { return nil }
        let uuid = name.dropFirst("Profile-".count).prefix(36)
        return UUID(uuidString: String(uuid)).map(BrowserProfileID.init(rawValue:))
    }
}
