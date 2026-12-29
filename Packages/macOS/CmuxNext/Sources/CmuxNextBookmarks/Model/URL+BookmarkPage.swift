public import Foundation

public extension URL {
    /// `cmux://bookmarks`, the manager page's address (a literal; /dev/null stands in rather than a trap).
    nonisolated static let bookmarkPage: URL = URL(string: "cmux://bookmarks") ?? URL(fileURLWithPath: "/dev/null")

    /// `cmux://bookmarks`, with or without a trailing slash, query or fragment.
    nonisolated var isBookmarkPage: Bool {
        guard let scheme, let host = host() else { return false }
        return Self.asciiMatchesLower(scheme, "cmux") && Self.asciiMatchesLower(host, "bookmarks")
    }

    private nonisolated static func asciiMatchesLower(_ text: String, _ lower: StaticString) -> Bool {
        lower.withUTF8Buffer { target in
            let utf8 = text.utf8
            guard utf8.count == target.count else { return false }
            var idx = utf8.startIndex
            for t in target {
                let b = utf8[idx]
                if ((b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b) != t { return false }
                idx = utf8.index(after: idx)
            }
            return true
        }
    }
}
