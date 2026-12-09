public import Foundation

/// `fs.list {path, filter, limit}` (`fs-v1`, cmux-tui `fs_ops/listing.rs`): the first page of the folders
/// at `path` (absolute, inside the daemon's roots) by name, dot entries left out. A symlink is listed
/// with the kind it points at (`targetKind`), so a link to a folder can be entered.
public nonisolated struct FileSystemListRequest: DaemonRequest {
    public static let command = "fs.list"
    public static let requiredCapability: String? = "fs-v1"
    /// The daemon's own cap on one page (`MAX_BATCH`).
    public static let maximumLimit = 1000

    public nonisolated struct Filter: Encodable, Sendable {
        public let kinds: [String]
    }

    public let path: String
    public let filter: Filter
    public let limit: Int

    public init(foldersIn path: String, limit: Int) {
        self.path = path
        self.filter = Filter(kinds: ["dir", "symlink"])
        self.limit = min(max(limit, 1), Self.maximumLimit)
    }

    public nonisolated struct Entry: Decodable, Sendable, Equatable {
        public let name: String
        /// `file`, `dir`, `symlink` or `other`.
        public let kind: String
        public let targetKind: String?

        /// A folder, or a link to one.
        public var isFolder: Bool { kind == "dir" || targetKind == "dir" }

        enum CodingKeys: String, CodingKey {
            case name, kind
            case targetKind = "target_kind"
        }
    }

    public nonisolated struct Response: Decodable, Sendable, Equatable {
        public let entries: [Entry]
        /// Entries the listing holds in all; more than `entries` when a cursor would page on.
        public let total: Int
    }
}
