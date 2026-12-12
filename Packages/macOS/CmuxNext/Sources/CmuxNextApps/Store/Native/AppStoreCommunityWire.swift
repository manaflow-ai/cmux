public import Foundation

// The Community shelf's replies (`apps.catalog.list|get {source: "community"}`, the extensions-community
// lane's owner): repo extensions and setups people publish, read from the owner's disk cache. Read
// tolerantly, as the store's other replies.

/// One community listing (`listings[]`, `on_other_devices[]`).
public nonisolated struct AppStoreCommunityRow: Sendable, Hashable, Identifiable, Decodable {
    /// `github.com/OWNER/REPO[/PATH]`.
    public var ref: String
    /// The app id once the owner knows it.
    public var app: String?
    /// `extension` or `setup`.
    public var kind: String
    public var name: String
    public var tagline: String?
    public var description: String
    public var author: String
    public var authorURL: URL?
    public var repository: URL?
    public var pageURL: URL?
    public var categories: [String]
    public var downloads: Int
    public var stars: Int
    public var updatedAt: Date?
    public var version: String?
    public var minCmux: String?
    public var commit: String?
    /// The app id `apps.install` takes for it.
    public var installApp: String?
    public var installed: Bool
    /// The other device it is installed on (an `on_other_devices` row), when the owner names it.
    public var device: String?
    public var id: String { ref }

    /// The row's one line: its tagline, else its description.
    public var oneLine: String { tagline ?? description }
}

/// One `catalog.list {source: "community"}` reply, its pages joined.
public nonisolated struct AppStoreCommunityPage: Sendable, Hashable, Decodable {
    public var rows: [AppStoreCommunityRow]
    /// Installed on the person's other devices, not on this Mac.
    public var elsewhere: [AppStoreCommunityRow]
    /// A refresh runs or the cache is stale: silent over rows, Loading over an empty cache.
    public var updating: Bool
    /// The owner's last refresh failed (the cache still shows).
    public var error: String?
}

/// `catalog.get {source: "community", ref}`.
public nonisolated struct AppStoreCommunityDetail: Sendable, Hashable, Identifiable, Decodable {
    public var row: AppStoreCommunityRow
    public var readme: String
    public var changelog: String?
    public var license: String?
    public var versions: [AppStoreVersionRow]
    public var id: String { row.ref }
}

nonisolated enum AppStoreCommunityWire {
    static let source = "community"
    static let kinds = ["extension", "setup"]
    static let sorts = ["featured", "downloads", "updated", "stars", "name"]

    /// The args of one community list read.
    static func listArgs(query: String, kind: String?, sort: String, refresh: Bool, cursor: String?) -> AppJSON {
        var args: [String: AppJSON] = ["source": .string(source), "sort": .string(sort), "limit": .number(Double(AppStoreWire.pageSize))]
        if !query.isEmpty { args["query"] = .string(query) }
        if let kind { args["kind"] = .string(kind) }
        if refresh { args["refresh"] = .bool(true) }
        if let cursor { args["cursor"] = .string(cursor) }
        return .object(args)
    }

    /// One page: its rows, the other devices' rows, the cache state and the next cursor.
    static func page(_ json: AppJSON) -> (page: AppStoreCommunityPage, next: String?) {
        let reply = AppStoreRules.read("app_store_community_page", json, as: Reply.self)
        return (reply?.page ?? AppStoreCommunityPage(rows: [], elsewhere: [], updating: false, error: nil), reply?.next)
    }

    private struct Reply: Decodable {
        var page: AppStoreCommunityPage
        var next: String?
    }
}
