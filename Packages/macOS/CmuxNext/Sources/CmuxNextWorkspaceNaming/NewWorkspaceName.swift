public import CmuxNextDaemon
import Foundation
import CmuxNextWakeups

/// The name a workspace made from dragged or moved tabs takes (Lawrence,
/// 2026-10-02: "workspace name should be adopted from the name of the tab
/// that was dragged out"). Pure, so every case is tested; the one shared
/// path `TabMoves.toNewWorkspace` (drag, tear-off, palette, CLI, Move Pane)
/// and `TabGroupMoves.toNewWorkspace` apply it.
public nonisolated struct NewWorkspaceName {
    public init() {}

    /// What the rule reads from one tab.
    public struct Tab: Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            case terminal, browser, remoteTerminal
            /// A conversation, page or app tab (a Home conversation, Settings, a file viewer, an
            /// app): its record's title is the `about:blank` placeholder, so `title` is the name
            /// the tab shows of its own, nil when it has none (a New Tab page, a chat, an
            /// untitled Home conversation). It never falls back to a folder.
            case page
        }
        public var kind: Kind
        /// The name the user gave the tab.
        public var userName: String?
        /// The terminal's live title (OSC 0/2), or the browser record's title.
        public var title: String?
        /// A browser's live page title (the page the app renders).
        public var pageTitle: String?
        public var url: String?
        public var cwd: String?

        public init(kind: Kind, userName: String?, title: String?, pageTitle: String?, url: String?, cwd: String?) {
            self.kind = kind
            self.userName = userName
            self.title = title
            self.pageTitle = pageTitle
            self.url = url
            self.cwd = cwd
        }
    }

    public static let maxLength = 80

    /// A workspace named after a browser tab on the New Tab page.
    static func newTabName(in bundle: Bundle) -> String {
        String(localized: "workspaceNaming.newTab", defaultValue: "New Tab", bundle: bundle)
    }

    public static var newTabName: String { newTabName(in: .localizedModule) }

    /// The name for a workspace made from `tab`, or nil to keep the
    /// daemon's default. Order: the tab's user name, then a browser's page
    /// title (else its host), or a terminal's live title (a bare shell name
    /// such as "zsh" reads as the directory instead), then the directory.
    public static func forTab(_ tab: Tab) -> String? {
        if let name = clean(tab.userName) { return name }
        switch tab.kind {
        case .browser:
            var cleanedURL: String?? = nil
            func urlMatches(_ title: String) -> Bool {
                if cleanedURL == nil { cleanedURL = .some(clean(tab.url)) }
                return title == (cleanedURL ?? nil)
            }
            if let title = clean(tab.pageTitle), !urlMatches(title) { return title }
            if let title = clean(tab.title), !urlMatches(title) { return title }
            // The New Tab page is "New Tab", as its tab reads, never its address's host ("newtab"). After any title: the
            // saved address lags a navigation by up to 500 ms, so a live page's title wins over a stale New Tab address.
            if let url = tab.url, BrowserNewTabURL.isNewTabPage(url) { return newTabName }
            let host = tab.url.flatMap(URL.init(string:))?.host().map { $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0 }
            return clean(host)
        case .page:
            return clean(tab.title).flatMap { isPlaceholder($0) ? nil : $0 }
        case .terminal, .remoteTerminal:
            // The title's text: the daemon already took an agent's spinner glyphs (`⠐ Fix the bug`) off it.
            if let title = clean(tab.title), !isBareShell(title), !isPlaceholder(title) { return title }
            let directory = tab.cwd.map(Self.lastPathComponent)
            return clean(directory == "/" ? nil : directory)
        }
    }

    /// The name for a workspace made from the last tab of another one
    /// (coordinator decision 2026-10-03): the old workspace's name when the
    /// user named it, else the tab's name.
    public static func forLastTab(workspaceName: String, workspaceTitle: String?, tab: Tab) -> String? {
        forLastTab(workspaceName: workspaceName, workspaceTitle: workspaceTitle, tabName: forTab(tab))
    }

    /// `forLastTab` with the tab's name already read (an agent chat's comes from its chat).
    public static func forLastTab(workspaceName: String, workspaceTitle: String?, tabName: String?,
                                  workspaceNameSource: WorkspaceNameSource = .auto, workspaceNameRevision: UInt64 = 0,
                                  allowsLegacyDefaults: Bool = true) -> String? {
        if let title = clean(workspaceTitle) { return title }
        let createdDefault = workspaceNameRevision == 0 && WorkspaceModel.isNumberedDefaultName(workspaceName)
        if workspaceNameSource == .user && !createdDefault && (workspaceNameRevision > 0 || !allowsLegacyDefaults),
           let name = clean(workspaceName) { return name }
        if !isDefaultWorkspaceName(workspaceName), let name = clean(workspaceName) { return name }
        return tabName
    }

    /// True for a name the daemon gave (`workspace-N`, its default; `WorkspaceModel.isDefaultName`).
    public static func isDefaultWorkspaceName(_ name: String) -> Bool { WorkspaceModel.isDefaultName(name) }

    /// The name for a workspace made from a tab group: its name, else its
    /// first tab's.
    public static func forGroup(name: String?, firstTab: Tab?) -> String? {
        clean(name) ?? firstTab.flatMap(forTab)
    }

    /// Shell names a terminal reports as its title while idle; they say
    /// nothing about the work, so the directory names the workspace.
    /// The blank page's and the New Tab page's addresses: what a conversation, page or app tab's
    /// record carries as its title, never a name.
    private static let placeholders: Set<String> = ["about:blank", "chrome://newtab", "chrome://newtab/"]

    @inline(__always)
    private static func asciiEqualsLower(_ value: String, _ expected: StaticString) -> Bool {
        guard value.utf8.count == expected.utf8CodeUnitCount else { return false }
        return expected.withUTF8Buffer { target in
            var index = 0
            for byte in value.utf8 {
                let lower = (byte >= 0x41 && byte <= 0x5A) ? (byte | 0x20) : byte
                if lower != target[index] { return false }
                index += 1
            }
            return true
        }
    }

    private static func isPlaceholder(_ title: String) -> Bool {
        switch title.utf8.count {
        case 11: return asciiEqualsLower(title, "about:blank")
        case 15: return asciiEqualsLower(title, "chrome://newtab")
        case 16: return asciiEqualsLower(title, "chrome://newtab/")
        default: return false
        }
    }

    private static func isBareShell(_ title: String) -> Bool {
        TerminalTitle.isBareShell(title)
    }

    static func lastPathComponent(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        let utf8 = path.utf8
        var end = utf8.endIndex
        while end > utf8.startIndex {
            let prev = utf8.index(before: end)
            if utf8[prev] != 0x2F { break }
            end = prev
        }
        guard end > utf8.startIndex else { return "/" }
        var start = end
        while start > utf8.startIndex {
            let prev = utf8.index(before: start)
            if utf8[prev] == 0x2F { break }
            start = prev
        }
        if start == utf8.startIndex && end == utf8.endIndex { return path }
        return String(path[start..<end])
    }

    @inline(__always)
    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || (byte >= 0x09 && byte <= 0x0D)
    }

    @inline(__always)
    private static func isASCIINewline(_ byte: UInt8) -> Bool {
        byte >= 0x0A && byte <= 0x0D
    }

    /// One line, trimmed, at most `maxLength` characters; nil when empty
    /// (`WorkspaceAutoName` names a workspace with it too).
    public static func clean(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var fastResult: String?? = nil
        raw.utf8.withContiguousStorageIfAvailable { buf in
            let count = buf.count
            var start = 0
            while start < count {
                let byte = buf[start]
                if byte >= 0x80 { fastResult = nil; return }
                if !isASCIIWhitespace(byte) { break }
                start += 1
            }
            if start == count {
                fastResult = .some(nil)
                return
            }
            var end = count - 1
            while end > start {
                let byte = buf[end]
                if byte >= 0x80 { fastResult = nil; return }
                if !isASCIIWhitespace(byte) { break }
                end -= 1
            }
            var hasNewline = false
            var index = start
            while index <= end {
                let byte = buf[index]
                if byte >= 0x80 { fastResult = nil; return }
                if isASCIINewline(byte) { hasNewline = true }
                index += 1
            }
            if !hasNewline {
                let len = end - start + 1
                if start == 0 && len == count && len <= maxLength {
                    fastResult = .some(raw)
                    return
                }
                let take = min(len, maxLength)
                fastResult = .some(String(decoding: buf[start..<(start + take)], as: UTF8.self))
                return
            }
            var out: [UInt8] = []
            out.reserveCapacity(min(end - start + 1, maxLength))
            var inNewline = false
            var pos = start
            while pos <= end && out.count < maxLength {
                let byte = buf[pos]
                if isASCIINewline(byte) {
                    if !inNewline {
                        out.append(0x20)
                        inNewline = true
                    }
                } else {
                    out.append(byte)
                    inNewline = false
                }
                pos += 1
            }
            fastResult = .some(String(decoding: out, as: UTF8.self))
        }
        if let resolved = fastResult { return resolved }
        let line = raw.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return line.isEmpty ? nil : String(line.prefix(maxLength))
    }
}
