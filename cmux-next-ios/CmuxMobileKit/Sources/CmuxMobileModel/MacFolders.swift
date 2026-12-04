import Foundation

/// One entry of a folder on the Mac, as acpmux lists it (`_acpmux/directories`, sorted there).
public struct MacFolderEntry: Identifiable, Hashable, Sendable {
    public enum Kind: String, Hashable, Sendable {
        case folder
        case file
        case link
    }

    /// The absolute path on the Mac (the entry's identity).
    public var path: String
    public var name: String
    public var kind: Kind
    /// A dot entry (shown only with hidden files on).
    public var hidden: Bool

    public init(path: String, name: String, kind: Kind, hidden: Bool) {
        self.path = path
        self.name = name
        self.kind = kind
        self.hidden = hidden
    }

    public var id: String { path }
    /// A folder (or a link the Mac resolves to one) opens; a file only shows.
    public var opens: Bool { kind != .file }
}

/// One page of one folder: acpmux reads one directory per request, sorts it and pages it.
public struct MacFolderPage: Hashable, Sendable {
    /// The folder, canonical (symlinks resolved).
    public var path: String
    /// Its parent; nil at `/`.
    public var parent: String?
    /// The Mac's home folder.
    public var home: String
    public var entries: [MacFolderEntry]
    /// The next page's cursor; nil at the end.
    public var nextCursor: String?
    /// How many entries the folder holds (with this page's hidden setting), when the Mac says.
    public var total: Int?

    public init(path: String, parent: String?, home: String, entries: [MacFolderEntry], nextCursor: String?, total: Int? = nil) {
        self.path = path
        self.parent = parent
        self.home = home
        self.entries = entries
        self.nextCursor = nextCursor
        self.total = total
    }

    /// The folder's path as crumbs from `/` (each crumb's own path), e.g. `/`, `/Users`, `/Users/a`.
    public static func crumbs(_ path: String) -> [(name: String, path: String)] {
        var crumbs: [(name: String, path: String)] = [("/", "/")]
        var walked = ""
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            walked += "/" + part
            crumbs.append((String(part), walked))
        }
        return crumbs
    }
}

/// The whole Mac's folders from a phone, and a new agent chat in any of them, as the Mac's New
/// Chat folder picker offers them.
@MainActor
public protocol MacFolderBrowsing: AnyObject {
    /// Whether this Mac can list its folders now (linked, acpmux ready).
    func canBrowseFolders(on macID: String) -> Bool
    /// One page of `path` (nil: the Mac's home folder), with or without hidden entries.
    func folderPage(_ path: String?, hidden: Bool, cursor: String?, on macID: String) async throws -> MacFolderPage
    /// The Mac's installed agents and their models (the agent picker).
    func agentCatalog(on macID: String) async throws -> AgentCatalog
    /// A new workspace whose only tab is a new agent chat in `folder`. Returns it once the Mac lists it.
    func startChat(inFolder folder: String, start: AgentChatStart, on macID: String) async throws -> Workspace
}

/// The folders this phone read lately, most recent last, each with the pages it read: going back
/// to a folder shows it at once. Bounded by folders and by entries; ``purge()`` drops it all (a
/// memory warning).
public struct MacFolderCache: Sendable {
    public struct Key: Hashable, Sendable {
        public var path: String
        public var hidden: Bool
        public init(path: String, hidden: Bool) {
            self.path = path
            self.hidden = hidden
        }
    }

    public let maxFolders: Int
    public let maxEntries: Int
    private var order: [Key] = []
    private var pages: [Key: MacFolderPage] = [:]
    public private(set) var entryCount = 0

    public init(maxFolders: Int = 24, maxEntries: Int = 6_000) {
        self.maxFolders = max(1, maxFolders)
        self.maxEntries = max(1, maxEntries)
    }

    public var count: Int { order.count }

    /// The folder as read (its pages joined), marked recently used.
    public mutating func page(_ key: Key) -> MacFolderPage? {
        guard let page = pages[key] else { return nil }
        touch(key)
        return page
    }

    /// Keeps `page` for `key` (replacing what was kept), then drops the least recently used
    /// folders past either bound. The folder just kept always stays.
    public mutating func keep(_ page: MacFolderPage, for key: Key) {
        if let old = pages[key] { entryCount -= old.entries.count }
        pages[key] = page
        entryCount += page.entries.count
        touch(key)
        while order.count > 1, order.count > maxFolders || entryCount > maxEntries {
            let dropped = order.removeFirst()
            if let gone = pages.removeValue(forKey: dropped) { entryCount -= gone.entries.count }
        }
    }

    /// Drops every folder (a memory warning).
    public mutating func purge() {
        order = []
        pages = [:]
        entryCount = 0
    }

    private mutating func touch(_ key: Key) {
        order.removeAll { $0 == key }
        order.append(key)
    }
}
