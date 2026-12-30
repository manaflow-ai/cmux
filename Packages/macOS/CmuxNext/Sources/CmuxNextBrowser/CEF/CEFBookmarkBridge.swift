public import CmuxNextBrowserCore
public import CmuxNextCompat
import Foundation; public import CmuxNextWakeups

/// The chrome.bookmarks bridge (plans/cmux-next/bookmarks.md section 4; fork
/// API 22). cmux owns the bookmark tree; Chromium's model of every persistent
/// Chromium profile caches it, so extensions see cmux's bookmarks and their
/// changes reach cmux. One cmux profile can have several Chromium stores (its
/// own and remote-localhost ones, `CEFProfileStorage`); each is synced alone.
/// Nodes carry Chromium ids (lowercase UUIDs); the roots are `bar` and `other`.
public final class CEFBookmarkBridge {
    public static let shared = CEFBookmarkBridge()

    /// A store's Chromium event, for the cmux profile the store belongs to.
    /// `.loaded` and `.reset` ask for `sync(store:treeJSON:)`.
    public var onEvent: ((_ profile: BrowserProfileID, _ store: String, _ event: CEFBookmarkEvent) -> Void)?

    /// Stores that reported, per cmux profile.
    public private(set) var stores: [BrowserProfileID: Set<String>] = [:]

    func arrived(json: String, cachePath: String) {
        guard let profile = Self.profile(ofCachePath: cachePath), let event = CEFBookmarkEvent(json: json) else { return }
        stores[profile, default: []].insert(cachePath)
        onEvent?(profile, cachePath, event)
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

/// One `cmux_bookmarks_observe` event.
public enum CEFBookmarkEvent: Equatable {
    case loaded
    case reset
    case added([CEFBookmarkNode])
    case changed(id: String, title: String, url: String?)
    case moved(id: String, parent: String, index: Int)
    case removed(id: String)
    case reordered(parent: String, children: [String])

    private nonisolated struct WireNode: Decodable {
        let id: String?
        let parent: String?
        let index: Int?
        let kind: String?
        let title: String?
        let url: String?
        let addedMs: Double?
        enum CodingKeys: String, CodingKey {
            case id, parent, index, kind, title, url
            case addedMs = "added_ms"
        }
        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try? c.decodeIfPresent(String.self, forKey: .id)
            parent = try? c.decodeIfPresent(String.self, forKey: .parent)
            index = try? c.decodeIfPresent(Int.self, forKey: .index)
            kind = try? c.decodeIfPresent(String.self, forKey: .kind)
            title = try? c.decodeIfPresent(String.self, forKey: .title)
            url = try? c.decodeIfPresent(String.self, forKey: .url)
            addedMs = try? c.decodeIfPresent(Double.self, forKey: .addedMs)
        }
    }

    private nonisolated struct WireEvent: Decodable {
        let op: String?
        let id: String?
        let title: String?
        let url: String?
        let parent: String?
        let index: Int?
        let children: [String]?
        let nodes: [WireNode]?
        enum CodingKeys: String, CodingKey { case op, id, title, url, parent, index, children, nodes }
        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            op = try? c.decodeIfPresent(String.self, forKey: .op)
            id = try? c.decodeIfPresent(String.self, forKey: .id)
            title = try? c.decodeIfPresent(String.self, forKey: .title)
            url = try? c.decodeIfPresent(String.self, forKey: .url)
            parent = try? c.decodeIfPresent(String.self, forKey: .parent)
            index = try? c.decodeIfPresent(Int.self, forKey: .index)
            children = try? c.decodeIfPresent([String].self, forKey: .children)
            nodes = try? c.decodeIfPresent([WireNode].self, forKey: .nodes)
        }
    }

    init?(json: String) {
        guard let wire = try? JSONCoders.decode(WireEvent.self, from: Data(json.utf8)),
              let op = wire.op else { return nil }
        let id = wire.id
        switch op {
        case "loaded": self = .loaded
        case "reset": self = .reset
        case "added":
            self = .added((wire.nodes ?? []).compactMap { w in
                guard let id = w.id, let parent = w.parent, let index = w.index, let kind = w.kind else { return nil }
                return CEFBookmarkNode(id: id, parent: parent, index: index, isFolder: kind == "folder",
                                       title: w.title ?? "", url: w.url, addedMs: w.addedMs)
            })
        case "changed":
            guard let id else { return nil }
            self = .changed(id: id, title: wire.title ?? "", url: wire.url)
        case "moved":
            guard let id, let parent = wire.parent, let index = wire.index else { return nil }
            self = .moved(id: id, parent: parent, index: index)
        case "removed":
            guard let id else { return nil }
            self = .removed(id: id)
        case "reordered":
            guard let parent = wire.parent, let children = wire.children else { return nil }
            self = .reordered(parent: parent, children: children)
        default: return nil
        }
    }
}

/// A Chromium bookmark node as the bridge reports it.
public struct CEFBookmarkNode: Equatable {
    public var id: String
    public var parent: String
    public var index: Int
    public var isFolder: Bool
    public var title: String
    public var url: String?
    public var addedMs: Double?

    init(id: String, parent: String, index: Int, isFolder: Bool, title: String, url: String?, addedMs: Double?) {
        self.id = id; self.parent = parent; self.index = index; self.isFolder = isFolder
        self.title = title; self.url = url; self.addedMs = addedMs
    }

    init?(_ object: [String: Any]) {
        guard let id = object["id"] as? String, let parent = object["parent"] as? String,
              let index = object["index"] as? Int, let kind = object["kind"] as? String else { return nil }
        self.id = id
        self.parent = parent
        self.index = index
        isFolder = kind == "folder"
        title = object["title"] as? String ?? ""
        url = object["url"] as? String
        addedMs = object["added_ms"] as? Double
    }
}
