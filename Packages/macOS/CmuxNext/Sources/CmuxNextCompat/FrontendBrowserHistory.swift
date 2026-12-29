public import Foundation

/// A frontend browser tab's session history (`frontend-browser-history-v1`):
/// its back/forward entries, oldest first, the current one, and where each
/// was scrolled.
public nonisolated struct FrontendBrowserHistory: Codable, Sendable, Equatable {
    public struct Entry: Codable, Sendable, Equatable {
        public var url: String
        public var title: String?
        public var scrollY: Double?
        public var formPost: Bool?

        public init(url: String, title: String? = nil, scrollY: Double? = nil, formPost: Bool? = nil) {
            self.url = url
            self.title = title
            self.scrollY = scrollY
            self.formPost = formPost
        }

        enum CodingKeys: String, CodingKey {
            case url, title
            case scrollY = "scroll_y"
            case formPost = "form_post"
        }

        var byteCount: Int { url.utf8.count + (title?.utf8.count ?? 0) + 48 }
    }

    public struct EngineState: Codable, Sendable, Equatable {
        public var engine: String
        public var data: String

        public init(engine: String, data: String) {
            self.engine = engine
            self.data = data
        }
    }

    public var entries: [Entry]
    public var index: Int
    public var engineState: EngineState?

    public init(entries: [Entry], index: Int, engineState: EngineState? = nil) {
        self.entries = entries
        self.index = index
        self.engineState = engineState
    }

    enum CodingKeys: String, CodingKey {
        case entries, index
        case engineState = "engine_state"
    }

    public static let maxStoredBytes = 60 * 1024

    public func with(engineState state: EngineState?, maxStoredBytes: Int = Self.maxStoredBytes) -> Self {
        var history = self
        history.engineState = state
        guard state != nil, let encoded = try? JSONCoders.encode(history), encoded.count <= maxStoredBytes else {
            history.engineState = nil
            return history
        }
        return history
    }

    public static let maxEntries = 25
    public static let maxBytes = 48 * 1024

    public func bounded(maxEntries: Int = Self.maxEntries, maxBytes: Int = Self.maxBytes) -> Self? {
        guard maxEntries > 0, entries.indices.contains(index) else { return nil }
        let current = entries[index]
        var start = index, end = index
        var bytes = current.byteCount
        while end - start + 1 < maxEntries {
            let back = start > 0 ? start - 1 : nil
            let forward = end < entries.count - 1 ? end + 1 : nil
            let fitting = [back, forward].compactMap(\.self).filter { candidate in
                entries.indices.contains(candidate) && bytes + entries[candidate].byteCount <= maxBytes
            }
            guard let next = fitting.min(by: { (($0 - index).magnitude, $0) < (($1 - index).magnitude, $1) }) else { break }
            bytes += entries[next].byteCount
            if next < start { start = next } else { end = next }
        }
        return FrontendBrowserHistory(entries: Array(entries.dropFirst(start).prefix(end - start + 1)), index: index - start,
                                      engineState: engineState)
    }
}
