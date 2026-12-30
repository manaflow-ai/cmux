import Foundation

/// An extension's omnibox keyword (`chrome.omnibox`, manifest
/// `omnibox.keyword`). Typing the keyword and a space (or Tab after the
/// keyword) in the omnibar starts a keyword session: the field then holds
/// only the text after the keyword, the extension gets every change and
/// answers with suggestions, and Enter hands the text to the extension
/// (keyword mode).
public nonisolated struct OmnibarKeyword: Hashable, Sendable {
    public var extensionID: String
    public var keyword: String
    /// The extension's name, shown in the chip.
    public var name: String
    /// `omnibox.setDefaultSuggestion`, shown for the typed text.
    public var defaultDescription: String?
    /// A search engine's keyword (Chrome's tab to search) instead of an
    /// extension's: the session searches with this engine
    /// (`BrowserSearchEngine+Keyword`); no extension takes part.
    public var searchEngine: BrowserSearchEngine?

    public init(extensionID: String, keyword: String, name: String, defaultDescription: String? = nil) {
        self.extensionID = extensionID
        self.keyword = keyword
        self.name = name
        self.defaultDescription = defaultDescription
    }

    /// The keyword `text` starts, followed by a space: the session's
    /// keyword and the text after that space. Keywords compare without case.
    static func match(_ text: String, in keywords: [OmnibarKeyword]) -> (keyword: OmnibarKeyword, rest: String)? {
        guard !keywords.isEmpty else { return nil }
        let fast: (OmnibarKeyword, String)?? = text.utf8.withContiguousStorageIfAvailable { tBuf -> (OmnibarKeyword, String)?? in
            guard BrowserUTF8FastPaths.isSafeASCII(tBuf) else { return nil }
            let tLen = tBuf.count
            for keyword in keywords where !keyword.keyword.isEmpty {
                let outcome: Bool? = keyword.keyword.utf8.withContiguousStorageIfAvailable { kBuf -> Bool? in
                    guard BrowserUTF8FastPaths.isSafeASCII(kBuf) else { return nil }
                    let kLen = kBuf.count
                    guard tLen > kLen && tBuf[kLen] == 0x20 else { return false }
                    return BrowserUTF8FastPaths.equalsCI(tBuf, 0, kLen, kBuf, 0, kLen)
                } ?? nil
                guard let matched = outcome else { return nil }
                if matched {
                    let restStart = keyword.keyword.utf8.count + 1
                    let rest = String(decoding: UnsafeBufferPointer(rebasing: tBuf[restStart..<tLen]), as: UTF8.self)
                    return .some((keyword, rest))
                }
            }
            return .some(nil)
        } ?? nil
        if let fast { return fast }

        for keyword in keywords where !keyword.keyword.isEmpty {
            let prefix = keyword.keyword + " "
            guard text.count >= prefix.count,
                  text.prefix(prefix.count).lowercased() == prefix.lowercased() else { continue }
            return (keyword, String(text.dropFirst(prefix.count)))
        }
        return nil
    }

    /// The keyword `text` is exactly (Tab starts its session). A search
    /// engine's keyword also matches its site as the field shows a completed
    /// address (`www.youtube.com/`, `youtube.com/`).
    static func exact(_ text: String, in keywords: [OmnibarKeyword]) -> OmnibarKeyword? {
        guard !keywords.isEmpty else { return nil }
        let fast: OmnibarKeyword?? = text.utf8.withContiguousStorageIfAvailable { tBuf -> OmnibarKeyword?? in
            guard BrowserUTF8FastPaths.isPureASCII(tBuf) else { return nil }
            let tLen = tBuf.count
            for keyword in keywords where !keyword.keyword.isEmpty {
                let outcome: Bool? = keyword.keyword.utf8.withContiguousStorageIfAvailable { kBuf -> Bool? in
                    guard BrowserUTF8FastPaths.isPureASCII(kBuf) else { return nil }
                    return BrowserUTF8FastPaths.equalsCI(tBuf, 0, tLen, kBuf, 0, kBuf.count)
                } ?? nil
                guard let matched = outcome else { return nil }
                if matched { return .some(keyword) }
            }
            var hostStart = 0
            var hostEnd = tLen
            if BrowserUTF8FastPaths.hasPrefixLowerASCII(tBuf, start: hostStart, end: hostEnd, "https://") { hostStart += 8 }
            if BrowserUTF8FastPaths.hasPrefixLowerASCII(tBuf, start: hostStart, end: hostEnd, "http://") { hostStart += 7 }
            if BrowserUTF8FastPaths.hasPrefixLowerASCII(tBuf, start: hostStart, end: hostEnd, "www.") { hostStart += 4 }
            if hostEnd > hostStart && tBuf[hostEnd - 1] == 0x2F { hostEnd -= 1 }
            for keyword in keywords where keyword.searchEngine != nil && !keyword.keyword.isEmpty {
                let outcome: Bool? = keyword.keyword.utf8.withContiguousStorageIfAvailable { kBuf -> Bool? in
                    guard BrowserUTF8FastPaths.isPureASCII(kBuf) else { return nil }
                    return BrowserUTF8FastPaths.equalsCI(tBuf, hostStart, hostEnd, kBuf, 0, kBuf.count)
                } ?? nil
                guard let matched = outcome else { return nil }
                if matched { return .some(keyword) }
            }
            return .some(nil)
        } ?? nil
        if let fast { return fast }

        let lowered = text.lowercased()
        if let keyword = keywords.first(where: { !$0.keyword.isEmpty && $0.keyword.lowercased() == lowered }) { return keyword }
        var host = lowered
        for prefix in ["https://", "http://", "www."] where host.hasPrefix(prefix) { host.removeFirst(prefix.count) }
        if host.hasSuffix("/") { host.removeLast() }
        return keywords.first { $0.searchEngine != nil && !$0.keyword.isEmpty && $0.keyword.lowercased() == host }
    }

    /// A suggestion row of the extension: `content` goes into the field and
    /// to the extension; `description` is what the row shows.
    public static func suggestionRow(extensionID: String, content: String, description: String, rank: Int) -> BrowserSuggestion {
        var components = URLComponents()
        components.scheme = "cmux-omnibox"
        components.host = extensionID.isEmpty ? "extension" : extensionID
        components.path = "/" + content
        let url = components.url ?? URL(string: "cmux-omnibox://extension/") ?? URL(fileURLWithPath: "/dev/null")
        var row = BrowserSuggestion(kind: .keyword, title: description.isEmpty ? content : description,
                                    detail: description.isEmpty || description == content ? "" : content,
                                    url: url, score: Double(1000 - rank))
        row.content = content
        return row
    }
}
