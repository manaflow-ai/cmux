import CmuxNextCompat
import Foundation

/// The names of page tabs that show a file or folder: a Markdown file, a code file, a Files or Find
/// folder, a diff's repository. Every place that names a tab (the strip, the sidebar's tab rows, the
/// palette, the tab switcher, the closed-tab toasts) reads them through the app's page tab store
/// (`InternalPageTabStore.storeTabItem`), so they never disagree.
///
/// - A Markdown file of this Mac reads like a web page in a browser tab: its own title (a leading H1
///   or a front-matter `title:`), else its file name. Any other file or folder: its name.
/// - Never the viewer's kind ("Markdown", "Editor", "Files"): that named five tabs alike
///   (Lawrence 2026-12-05). Tabs of one pane named alike add their folder (``DocumentTitleRule/disambiguated(_:path:among:)``).
///
/// Headings are observed per path, so a tab renames when its file's H1 changes on disk or as typed.
///
/// A file whose last tab closed is read again when next asked (it may change unseen). Until that read is in, a tab
/// that comes back on it (Reopen Closed Tab) is named for the title it closed with (``closedLimit``): it read its
/// file name first, and its title a few refreshes later (film of a bench build, 2026-12-08).
@MainActor
public final class PageTabDocumentTitles {
    /// The titles kept of files whose last tab closed.
    public static let closedLimit = 8
    /// Those titles, oldest first, each path once: what a tab that comes back is named until its file is read again.
    private var closed: [(path: String, heading: String)] = []
    /// Each Markdown file's title by path (`""`: it has none). Fed by the file pages' disk changes and
    /// edits (``read(_:of:)``); a path no page read yet is read once (``name(of:heading:)``).
    private let headings = ObservedMap<String, String>(sparse: true)
    /// Paths whose heading is being read, with the generation the read belongs to (``forget(_:)`` starts a new one).
    private var reading: [String: Int] = [:]
    private var generation = 0
    /// Paths that could not be read (gone, not on disk): named by file name until a page reads them or they are forgotten.
    private var unreadable: Set<String> = []
    /// One serial queue for the reads: a stalled volume holds it, never the shared task pool.
    private nonisolated let readQueue = DispatchQueue(label: "cmux.page-tab-titles", qos: .utility)

    public init() {}

    /// The name of a tab that shows `path`. `heading`: `path` is a Markdown file of this Mac, named
    /// for its title once known (an unknown one is read once, off the main actor).
    public func name(of path: String, heading: Bool) -> String {
        (heading ? self.heading(of: path) : nil) ?? DocumentTitleRule.fileName(path)
    }

    private func heading(of path: String) -> String? {
        if let known = headings[path] { return known.isEmpty ? nil : known }
        guard !unreadable.contains(path) else { return nil }
        let closedWith = closed.isEmpty ? nil : closed.last { $0.path == path }?.heading
        guard reading[path] == nil else { return closedWith }
        generation += 1
        let queue = readQueue, started = generation
        reading[path] = started
        // task-owner: one bounded read (``DocumentTitleRule/headLimit``) per path; it ends when the read does.
        Task { [weak self] in
            let heading: String?? = await withCheckedContinuation { done in
                queue.async { done.resume(returning: DocumentTitleRule.head(of: path).map(DocumentTitleRule.heading(in:))) }
            }
            // A page's newer text (a disk change, an edit) recorded meanwhile, or a forget, wins over this read.
            guard let self, self.reading[path] == started else { return }
            self.reading[path] = nil
            if let heading {
                if self.headings.value(of: path) == nil { self.record(heading, of: path) }
            } else {
                self.unreadable.insert(path)
                // Named for the title it closed with until now: it has none any more, and its readers hear that.
                if self.closed.contains(where: { $0.path == path }) { self.record(nil, of: path) }
            }
        }
        return closedWith
    }

    /// No page shows `path` any more: its heading is read again when next asked (it may change unseen), and names a
    /// tab that comes back on it until then.
    public func forget(_ path: String) {
        let heading = headings.removeValue(forKey: path)
        closed.removeAll { $0.path == path }
        if let heading, !heading.isEmpty { closed.append((path, heading)) }
        if closed.count > Self.closedLimit { closed.removeFirst(closed.count - Self.closedLimit) }
        reading[path] = nil
        unreadable.remove(path)
    }

    /// A file page saw `text` as `path`'s content (loaded, on disk, or typed).
    public func read(_ text: String, of path: String) {
        unreadable.remove(path)
        record(DocumentTitleRule.heading(in: text), of: path)
    }

    private func record(_ heading: String?, of path: String) {
        closed.removeAll { $0.path == path }
        if headings.value(of: path) != heading ?? "" { headings[path] = heading ?? "" }
    }
}

/// The text rules behind ``PageTabDocumentTitles``.
public nonisolated struct DocumentTitleRule {
    public nonisolated init() {}
    /// How much of a file is read for its title.
    public static let headLimit = 16 * 1024
    /// The longest title kept (the strip truncates sooner; the hover card shows the path).
    public static let titleLimit = 200

    /// The last component of `path` (`/` for the root).
    /// Pure UTF-8 slicing avoids Objective-C `NSPathStore2` bridging and autorelease churn on the main thread.
    public static func fileName(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        let utf8 = path.utf8
        var end = utf8.endIndex
        while end > utf8.startIndex {
            let prev = utf8.index(before: end)
            if utf8[prev] != UInt8(ascii: "/") { break }
            end = prev
        }
        if end == utf8.startIndex { return "/" }
        var start = end
        while start > utf8.startIndex {
            let prev = utf8.index(before: start)
            if utf8[prev] == UInt8(ascii: "/") { break }
            start = prev
        }
        return String(path[start..<end])
    }

    /// `name`, with as much of `path`'s folder as tells it apart from every other path in `paths`.
    public static func disambiguated(_ name: String, path: String, among paths: Set<String>) -> String {
        let others = paths.subtracting([path])
        guard !others.isEmpty else { return name }
        let mine = folders(path, named: name), theirs = others.map { folders($0, named: name) }
        guard !mine.isEmpty else { return name }
        for depth in 1...mine.count {
            let end = mine.prefix(depth)
            if theirs.allSatisfy({ !$0.prefix(depth).elementsEqual(end) }) {
                return disambiguatedTitle(name, folder: end.reversed().joined(separator: "/"))
            }
        }
        return disambiguatedTitle(name, folder: mine.reversed().joined(separator: "/"))
    }

    /// A tab's name with the end of its folder path ("README.md — docs").
    static func disambiguatedTitle(_ name: String, folder: String) -> String {
        String(format: String(localized: "pageTab.title.disambiguated", defaultValue: "%1$@ — %2$@", bundle: .localizedModule), name, folder)
    }

    /// `path`'s components nearest first, without its last one when that is `name` (a file named
    /// for itself); a heading's file name stays, so two files of one folder and one heading differ.
    private static func folders(_ path: String, named name: String) -> [String] {
        var parts = path.split(separator: "/").map(String.init)
        if parts.last == name { parts.removeLast() }
        return parts.reversed()
    }

    /// The first ``headLimit`` bytes of the file at `path`, nil when it cannot be read.
    public static func head(of path: String) -> String? {
        let url = URL(fileURLWithPath: path)
        let values = try? url.blockingResourceValues(forKeys: [.isRegularFileKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
        // Never a pipe, a device or a cloud file that is not on disk (a read would block or download it).
        guard values?.isRegularFile == true, values?.isUbiquitousItem != true || values?.ubiquitousItemDownloadingStatus == .current,
              let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.blockingRead(upToCount: headLimit) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// A Markdown document's own title: a front-matter `title:`, else its first heading when that is
    /// an H1 (ATX `# T` or setext `T` over `===`). Nil when the first heading is a lower level or
    /// there is none. Fenced code and HTML comments are skipped.
    private nonisolated static let frontMatterTitleTrimSet = CharacterSet(charactersIn: " \t\"'")

    public static func heading(in text: String) -> String? {
        var lines = text.prefix(headLimit).split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.hasSuffix("\r") ? $0.dropLast() : $0 }
        if let first = lines.first, first.hasPrefix("\u{FEFF}") { lines[0] = first.dropFirst() }
        var index = 0
        // Front matter: a `---` first line closed by `---` or `...` within 40 lines (else a rule, not YAML).
        if lines.first.map({ $0.trimmingCharacters(in: .whitespaces) == "---" }) == true,
           let close = lines.prefix(41).dropFirst().firstIndex(where: { ["---", "..."].contains($0.trimmingCharacters(in: .whitespaces)) }) {
            index = close + 1
            if let line = lines[1..<close].first(where: { $0.hasPrefix("title:") }) {
                let value = clean(String(line.dropFirst(6)).trimmingCharacters(in: Self.frontMatterTitleTrimSet))
                if !value.isEmpty { return value }
            }
        }
        var fence: String?, comment = false, paragraph: [String] = []
        while index < lines.count {
            let raw = lines[index], line = raw.trimmingCharacters(in: .whitespaces)
            let indent = raw.prefix(while: { $0 == " " || $0 == "\t" }).reduce(0) { $1 == "\t" ? ($0 / 4 + 1) * 4 : $0 + 1 } // a tab: to the next 4 columns
            index += 1
            if let open = fence { // closed by a run of its character at least as long, and nothing else
                let run = line.prefix(while: { $0 == open.first })
                if indent < 4, run.count >= open.count, line.dropFirst(run.count).allSatisfy(\.isWhitespace) { fence = nil }
                continue
            }
            if comment {
                if line.contains("-->") { comment = false }
                continue
            }
            if indent > 3 { // indented code, or a paragraph's continuation
                if !paragraph.isEmpty { paragraph.append(line) }
                continue
            }
            if line.hasPrefix("```") || line.hasPrefix("~~~") {
                fence = String(line.prefix(while: { $0 == line.first }))
                paragraph = []
                continue
            }
            if line.hasPrefix("<!--") {
                comment = !line.contains("-->")
                paragraph = []
                continue
            }
            if line.isEmpty {
                paragraph = []
                continue
            }
            if line.hasPrefix("#") {
                let level = line.prefix(while: { $0 == "#" }).count
                let rest = line.dropFirst(level)
                if level <= 6, rest.isEmpty || rest.first == " " || rest.first == "\t" {
                    guard level == 1 else { return nil }
                    var title = rest.trimmingCharacters(in: .whitespaces)
                    // A closing run of #s is not part of the title.
                    if let match = Self.closingHashesRegex?.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)),
                       let closing = Range(match.range, in: title) { title.removeSubrange(closing) }
                    let cleaned = clean(title)
                    return cleaned.isEmpty ? nil : cleaned
                }
            }
            if !paragraph.isEmpty, line.allSatisfy({ $0 == "=" }) { // a setext H1: the paragraph above it
                let cleaned = clean(paragraph.joined(separator: " "))
                return cleaned.isEmpty ? nil : cleaned
            }
            if !paragraph.isEmpty, line.allSatisfy({ $0 == "-" }) { return nil } // a setext H2 comes first
            paragraph.append(line)
        }
        return nil
    }

    private static let closingHashesRegex = try? NSRegularExpression(pattern: #"(^|\s)#+\s*$"#)
    private static let cleanReplacements: [(NSRegularExpression, String)] = [
        (#"!?\[([^\]]*)\]\([^)]*\)"#, "$1"), (#"</?[A-Za-z][^>]*>"#, ""), (#"(\*\*|__)(\S(?:.*?\S)?)\1"#, "$2"),
        (#"(?<![\w*])\*(\S(?:.*?\S)?)\*(?![\w*])"#, "$1"), (#"`([^`]*)`"#, "$1"), (#"\\([!-/:-@\[-`{-~])"#, "$1"),
    ].compactMap { pattern, template in (try? NSRegularExpression(pattern: pattern)).map { ($0, template) } }

    /// A heading's text as a tab shows it: link and image text without their targets, no HTML tags,
    /// paired emphasis or code marks or escapes, one space between words.
    public static func clean(_ text: String) -> String {
        var text = text
        for (regex, template) in Self.cleanReplacements {
            text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
        }
        text = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return text.count > titleLimit ? String(text.prefix(titleLimit)) + "…" : text
    }
}
