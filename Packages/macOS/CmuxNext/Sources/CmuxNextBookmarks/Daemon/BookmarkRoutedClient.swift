import CmuxNextCompat
public import CmuxNextPageContract
public import Foundation
import os

/// The home daemon's routed `bookmarks.*` ops (cmux-tui spec/page-router.md, owner
/// `bookmarks.tree`): the Netscape file, the imports, the search and the omnibar rank run there
/// (cmux-bookmarks-ops), on the tree the daemon stores. The app only sends and decodes.
public nonisolated struct BookmarkRoutedClient: Sendable {
    /// Sends one routed op as UTF-8 JSON params and returns the UTF-8 JSON result bytes.
    public typealias SendJSON = @Sendable (_ operation: String, _ paramsData: Data, _ idempotencyKey: String?) async throws -> Data

    private let sendJSON: SendJSON

    public init(sendJSON: @escaping SendJSON) {
        self.sendJSON = sendJSON
    }

    /// What one browser source's import did.
    public nonisolated struct SourceCounts: Sendable, Equatable {
        public var added = 0
        public var duplicates = 0
    }

    /// A Netscape file with no bookmark in it.
    public nonisolated struct FileEmpty: Error, Sendable {
        public init() {}
    }

    /// A routed bookmark reply lacked an expected field.
    public nonisolated struct MalformedReply: LocalizedError, Sendable {
        public let reason: String
        public var errorDescription: String? { reason }
    }

    /// Runs one routed op. Mutations carry a fresh idempotency key.
    func send(_ operation: String, _ params: [String: JSONValue], mutation: Bool = false) async throws -> JSONValue {
        let data = try JSONCoders.encode(params)
        let reply = try await sendJSON(operation, data, mutation ? UUID().uuidString.lowercased() : nil)
        return try JSONCoders.decode(JSONValue.self, from: reply)
    }

    /// `profile`'s tree as a Netscape bookmark file.
    @concurrent public func exportHTML(profile: String) async throws -> String {
        let result = try await send("bookmarks.export", ["browser_profile_id": .string(profile),
                                                         "bar_title": .string(BookmarkStrings.barTitle)])
        guard let html = result["html"]?.stringValue else { throw MalformedReply(reason: "bookmarks.export answered without html") }
        return html
    }

    /// A Netscape file into one new `folderTitle` folder at the end of the bar. Throws
    /// ``FileEmpty`` when the file holds no bookmark.
    @concurrent public func importHTML(_ html: String, folderTitle: String, profile: String) async throws {
        _ = try await send("bookmarks.import_html", [
            "browser_profile_id": .string(profile), "html": .string(html),
            "folder_title": .string(folderTitle), "bar_title": .string(BookmarkStrings.barTitle),
        ], mutation: true)
    }

    /// One browser source's bookmarks replace its folder on the bar (one folder per source,
    /// replaced in place); no items removes it.
    @discardableResult
    @concurrent public func importSource(_ items: [BookmarkImportItem], title: String, sourceKey: String, profile: String) async throws
        -> SourceCounts {
        let rows: [JSONValue] = items.map { item in
            var row: [String: JSONValue] = ["title": .string(item.title), "url": .string(item.url.absoluteString),
                                            "folder_path": .array(item.folderPath.map(JSONValue.string))]
            if let created = item.created { row["created_ms"] = .number(Double(BookmarkTime.ms(created))) }
            return .object(row)
        }
        let result = try await send("bookmarks.import_source", [
            "browser_profile_id": .string(profile), "title": .string(title), "source_key": .string(sourceKey),
            "items": .array(rows),
        ], mutation: true)
        return SourceCounts(added: Int(result["added"]?.doubleValue ?? 0), duplicates: Int(result["duplicates"]?.doubleValue ?? 0))
    }

    /// `profile`'s stored tree, as the daemon has it now (`bookmarks.list`).
    @concurrent public func tree(profile: String) async throws -> BookmarkTree {
        let result = try await send("bookmarks.list", ["browser_profile_id": .string(profile)])
        return BookmarkTree(ordered: try Self.nodes(result["bookmarks"]))
    }

    /// One browser source's folder as the daemon stores it now, as a draft that puts it back;
    /// nil when it has none. Throws when the daemon cannot be read.
    @concurrent public func sourceDraft(_ sourceKey: String, profile: String) async throws -> BookmarkDraft? {
        let stored = try await tree(profile: profile)
        return stored.folder(sourceKey: sourceKey).flatMap { stored.draft(of: $0.id) }
    }

    /// Removes one browser source's folder in the daemon (one transaction), whatever the app's
    /// tree shows yet. A failure is logged.
    public func removeSource(_ sourceKey: String, profile: String) {
        // task-owner: one routed removal per undone source; ends with its reply
        Task {
            do { try await importSource([], title: "", sourceKey: sourceKey, profile: profile) } catch {
                Self.logger.error("undo bookmarks import \(sourceKey, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }
    }

    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "bookmarks")

    /// Nodes whose title or URL holds every term of `text`, in tree order (folders by title).
    @concurrent public func search(_ text: String, profile: String, limit: Int? = nil) async throws -> [BookmarkNode] {
        var params: [String: JSONValue] = ["browser_profile_id": .string(profile), "text": .string(text)]
        if let limit { params["limit"] = .number(Double(limit)) }
        return try Self.nodes(try await send("bookmarks.search", params)["bookmarks"])
    }

    /// URL bookmarks for `text` in the omnibar's order, best first, one per page.
    @concurrent public func rank(_ text: String, profile: String, limit: Int) async throws -> [BookmarkNode] {
        let result = try await send("bookmarks.rank", ["browser_profile_id": .string(profile), "text": .string(text),
                                                       "limit": .number(Double(limit))])
        return try Self.nodes(.array(result["matches"]?.arrayValue?.compactMap { $0["bookmark"] } ?? []))
    }

    static func nodes(_ value: JSONValue?) throws -> [BookmarkNode] {
        guard let value else { return [] }
        return try JSONCoders.decode([BookmarkNode].self, from: JSONCoders.encode(value))
    }

}
