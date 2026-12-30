#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// Pre-folded flat byte index for a Native New Tab snapshot (`AgentPaneOmnibar` + `NativeNewTabSources`).
///
/// Built lazily once on the first non-empty keystroke after the page or chats snapshot changes.
/// All safe-ASCII searchable strings are lowercased once into a single contiguous `[UInt8]` buffer
/// so subsequent keystrokes search via `memchr` + `memcmp` with zero `String.lowercased()` allocations.
/// Any field containing non-ASCII bytes or CR (`0x0D`) stores its pre-lowercased `String` in a side
/// table and falls back to exact Unicode matching.
nonisolated struct NativeNewTabIndex: Sendable {
    /// Reference to a pre-folded field:
    /// - `length == 0 && offset == 0`: empty or nil field
    /// - `offset == .max`: Unicode fallback string at `unicodeStrings[Int(length)]`
    /// - otherwise: pre-lowercased safe-ASCII slice `bytes[Int(offset)..<Int(offset + length)]`
    struct Span: Sendable {
        let offset: UInt32
        let length: UInt32

        static let empty = Span(offset: 0, length: 0)
        @inline(__always) var isEmpty: Bool { offset == 0 && length == 0 }
        @inline(__always) var isUnicode: Bool { offset == .max }
    }

    struct TabEntry: Sendable {
        let title: Span
        let detail: Span
        let workspace: Span
    }

    struct WorkspaceEntry: Sendable {
        let name: Span
        let detail: Span
    }

    struct PageEntry: Sendable {
        let title: Span
        let url: Span
    }

    struct ActionEntry: Sendable {
        let title: Span
        let keywordStart: UInt32
        let keywordCount: UInt32
    }

    let bytes: [UInt8]
    let unicodeStrings: [String]
    let tabs: [TabEntry]
    let workspaces: [WorkspaceEntry]
    let history: [PageEntry]
    let bookmarks: [PageEntry]
    let actions: [ActionEntry]
    let actionKeywords: [Span]
    let chatTitles: [Span]
    let normalizedFolders: [String]
    let folderPathSpans: [Span]
    let folderNameSpans: [Span]
    let sources: NativeNewTabSources

    init(omnibar: AgentPaneOmnibar, sources: NativeNewTabSources) {
        self.sources = sources
        var bytes: [UInt8] = []
        var unicodeStrings: [String] = []

        // Estimate total searchable byte count to avoid repeated buffer growth.
        var estBytes = (omnibar.tabs.count + omnibar.workspaces.count + omnibar.history.count
            + omnibar.bookmarks.count + omnibar.actions.count + sources.chats.count + sources.folders.count) * 48
        if estBytes < 256 { estBytes = 256 }
        bytes.reserveCapacity(estBytes)

        func add(_ text: String?) -> Span {
            guard let text, !text.isEmpty else { return .empty }
            let encoded: Span?? = text.utf8.withContiguousStorageIfAvailable { buf -> Span? in
                guard NativeNewTabText.isSafeASCIIBuffer(buf), let base = buf.baseAddress else { return nil }
                let count = buf.count
                let start = bytes.count
                guard start + count < Int(UInt32.max) else { return nil }

                for i in 0..<count {
                    bytes.append(NativeNewTabText.asciiLower(base[i]))
                }
                return Span(offset: UInt32(start), length: UInt32(count))
            }
            if let encoded, let span = encoded { return span }
            let idx = unicodeStrings.count
            unicodeStrings.append(text.lowercased())
            return Span(offset: .max, length: UInt32(idx))
        }

        var tabs: [TabEntry] = []
        tabs.reserveCapacity(omnibar.tabs.count)
        for tab in omnibar.tabs {
            tabs.append(TabEntry(title: add(tab.title), detail: add(tab.detail), workspace: add(tab.workspace)))
        }

        var workspaces: [WorkspaceEntry] = []
        workspaces.reserveCapacity(omnibar.workspaces.count)
        for ws in omnibar.workspaces {
            workspaces.append(WorkspaceEntry(name: add(ws.name), detail: add(ws.detail)))
        }

        var history: [PageEntry] = []
        history.reserveCapacity(omnibar.history.count)
        for page in omnibar.history {
            history.append(PageEntry(title: add(page.title), url: add(page.url)))
        }

        var bookmarks: [PageEntry] = []
        bookmarks.reserveCapacity(omnibar.bookmarks.count)
        for bm in omnibar.bookmarks {
            bookmarks.append(PageEntry(title: add(bm.title), url: add(bm.url)))
        }

        var actions: [ActionEntry] = []
        actions.reserveCapacity(omnibar.actions.count)
        var actionKeywords: [Span] = []
        for action in omnibar.actions {
            let titleSpan = add(action.title)
            let kwStart = UInt32(actionKeywords.count)
            for kw in action.keywords {
                actionKeywords.append(add(kw))
            }
            actions.append(ActionEntry(title: titleSpan, keywordStart: kwStart, keywordCount: UInt32(action.keywords.count)))
        }

        var chatTitles: [Span] = []
        chatTitles.reserveCapacity(sources.chats.count)
        for chat in sources.chats {
            chatTitles.append(add(chat.title))
        }

        var normalizedFolders: [String] = []
        var folderPathSpans: [Span] = []
        var folderNameSpans: [Span] = []
        normalizedFolders.reserveCapacity(sources.folders.count)
        folderPathSpans.reserveCapacity(sources.folders.count)
        folderNameSpans.reserveCapacity(sources.folders.count)
        let home = sources.home
        for raw in sources.folders {
            let folder = NativeNewTabText.stripSingleTrailingSlash(raw)
            if folder == home { continue }
            normalizedFolders.append(folder)
            let pathSpan = add(folder)
            folderPathSpans.append(pathSpan)
            if !pathSpan.isUnicode && !pathSpan.isEmpty {
                let start = Int(pathSpan.offset)
                let len = Int(pathSpan.length)
                let r = bytes.withUnsafeBufferPointer { buf -> (start: Int, length: Int) in
                    guard let base = buf.baseAddress else { return (0, 0) }
                    return NativeNewTabText.asciiBasenameRange(in: base + start, count: len)
                }
                folderNameSpans.append(Span(offset: UInt32(start + r.start), length: UInt32(r.length)))
            } else {
                folderNameSpans.append(add(NativeNewTabSources.name(of: folder)))
            }
        }

        self.bytes = bytes
        self.unicodeStrings = unicodeStrings
        self.tabs = tabs
        self.workspaces = workspaces
        self.history = history
        self.bookmarks = bookmarks
        self.actions = actions
        self.actionKeywords = actionKeywords
        self.chatTitles = chatTitles
        self.normalizedFolders = normalizedFolders
        self.folderPathSpans = folderPathSpans
        self.folderNameSpans = folderNameSpans
    }

    @inline(__always)
    func scoreSpan(
        _ span: Span, needle: NativeNewTabNeedle,
        nBase: UnsafePointer<UInt8>, nLen: Int, firstByte: UInt8, allowSub: Bool,
        hayBuf: UnsafePointer<UInt8>?, minScore: Int
    ) -> Int {
        if span.isEmpty { return 0 }
        if span.isUnicode {
            return NativeNewTabText.matchScorePreloweredUnicode(needle, in: unicodeStrings[Int(span.length)])
        }
        guard let hayBuf else { return 0 }
        return NativeNewTabText.matchScoreFoldedASCII(
            nBase: nBase, nLen: nLen, firstByte: firstByte, allowSub: allowSub,
            hayBase: hayBuf + Int(span.offset), hayLen: Int(span.length), minScore: minScore
        )
    }

    @inline(__always)
    func spanEquals(
        _ span: Span, needle: NativeNewTabNeedle,
        nBase: UnsafePointer<UInt8>, nLen: Int, hayBuf: UnsafePointer<UInt8>?
    ) -> Bool {
        if span.isEmpty { return nLen == 0 }
        if span.isUnicode {
            return unicodeStrings[Int(span.length)] == needle.loweredString
        }
        guard Int(span.length) == nLen, let hayBuf else { return false }
        return nLen == 0 || memcmp(hayBuf + Int(span.offset), nBase, nLen) == 0
    }

    @inline(__always)
    func spanHasPrefix(
        _ span: Span, prefix: NativeNewTabNeedle,
        pBase: UnsafePointer<UInt8>, pLen: Int, hayBuf: UnsafePointer<UInt8>?
    ) -> Bool {
        if span.isEmpty { return pLen == 0 }
        if span.isUnicode {
            return unicodeStrings[Int(span.length)].hasPrefix(prefix.loweredString)
        }
        guard Int(span.length) >= pLen, let hayBuf else { return false }
        return pLen == 0 || memcmp(hayBuf + Int(span.offset), pBase, pLen) == 0
    }
}
