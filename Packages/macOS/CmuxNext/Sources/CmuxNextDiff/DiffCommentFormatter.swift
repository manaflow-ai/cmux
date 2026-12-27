import CmuxNextPageContract
import Foundation

/// Constructable O(N) comment thread deduplicator, lookup indexer, and single-pass Markdown
/// prompt formatter for browser and terminal comment threads.
nonisolated struct DiffCommentFormatter: Sendable {
    struct StorePlace: Hashable, Sendable {
        let storeID: ObjectIdentifier
        let root: String
    }

    init() {}

    /// Returns sent browser comments on `url` with a non-empty selector, oldest first, keeping
    /// only the newest comment per selector in O(N) time.
    func keptBrowserThreads(in comments: JSONValue?, url: String) -> [BrowserKeptThread] {
        guard let records = comments?.arrayValue, !records.isEmpty else { return [] }
        var seen: Set<String> = []
        var out: [BrowserKeptThread] = []
        for record in records.reversed() {
            guard record["surface"]?.stringValue == "browser",
                  record["url"]?.stringValue == url,
                  let id = record["id"]?.stringValue,
                  let selector = record["selector"]?.stringValue, !selector.isEmpty,
                  record["sentIn"]?.stringValue != nil else { continue }
            guard seen.insert(selector).inserted else { continue }
            let reply = CommentThread.agentReply(of: record)
            let thread = BrowserCommentThread(commentID: id, state: reply == nil ? .sent : .answered, reply: reply)
            out.append(BrowserKeptThread(selector: selector, message: record["message"]?.stringValue ?? "", thread: thread))
        }
        out.reverse()
        return out
    }

    /// Indexes a `diff.comments.list` `comments` array by comment `id` (keeping first occurrence)
    /// so ``BrowserCommentThreads/refresh()`` resolves each thread in O(1).
    func indexCommentsByID(_ comments: JSONValue?) -> [String: JSONValue] {
        guard let records = comments?.arrayValue, !records.isEmpty else { return [:] }
        var byID: [String: JSONValue] = [:]
        byID.reserveCapacity(records.count)
        for record in records {
            if let id = record["id"]?.stringValue, byID[id] == nil {
                byID[id] = record
            }
        }
        return byID
    }

    /// Formats a terminal comment selection and note as a Markdown blockquote in a single UTF-8 pass.
    func formatTerminalPrompt(title: String?, cwd: String?, quote: String, message: String) -> String {
        let headingExtra = (title?.utf8.count ?? 0) + (cwd?.utf8.count ?? 0) + 24
        var out: [UInt8] = []
        out.reserveCapacity(headingExtra + quote.utf8.count + quote.utf8.count / 16 + message.utf8.count + 16)

        appendASCII("> **Terminal", into: &out)
        if let title, !title.isEmpty {
            appendUTF8(" · ", into: &out)
            appendString(title, into: &out)
        }
        if let cwd, !cwd.isEmpty {
            appendASCII(" (`", into: &out)
            appendString(cwd, into: &out)
            appendASCII("`)", into: &out)
        }
        appendASCII("**\n", into: &out)

        var quoteCopy = quote
        quoteCopy.withUTF8 { bytes in
            var end = bytes.count
            // Match Swift `while body.hasSuffix("\n") || body.hasSuffix("\r") { body.removeLast() }`:
            // CR+LF is a single grapheme cluster in Swift, so only standalone LF or trailing CR strips.
            while end > 0 {
                let last = bytes[end &- 1]
                if last == 0x0D {
                    end &-= 1
                } else if last == 0x0A && (end == 1 || bytes[end &- 2] != 0x0D) {
                    end &-= 1
                } else {
                    break
                }
            }
            var pos = 0
            while pos <= end {
                var lineEnd = pos
                while lineEnd < end {
                    if bytes[lineEnd] == 0x0A && (lineEnd == 0 || bytes[lineEnd - 1] != 0x0D) { break }
                    lineEnd &+= 1
                }
                if lineEnd == pos {
                    out.append(0x3E) // ">"
                } else {
                    out.append(0x3E) // ">"
                    out.append(0x20) // " "
                    out.append(contentsOf: bytes[pos..<lineEnd])
                }
                if lineEnd == end { break }
                out.append(0x0A)
                pos = lineEnd &+ 1
            }
        }

        appendTrimmedNote(message, into: &out)
        return String(decoding: out, as: UTF8.self)
    }

    private func appendTrimmedNote(_ message: String, into out: inout [UInt8]) {
        var copy = message
        let needsFallback = copy.withUTF8 { bytes -> Bool in
            var start = 0
            var end = bytes.count
            while start < end && isASCIIWhitespace(bytes[start]) { start &+= 1 }
            while end > start && isASCIIWhitespace(bytes[end &- 1]) { end &-= 1 }
            if start == end { return false }
            if bytes[start] >= 0x80 || bytes[end &- 1] >= 0x80 { return true }
            out.append(0x0A)
            out.append(0x0A)
            out.append(contentsOf: bytes[start..<end])
            return false
        }
        if needsFallback {
            let note = message.trimmingCharacters(in: .whitespacesAndNewlines)
            if !note.isEmpty {
                out.append(0x0A)
                out.append(0x0A)
                appendString(note, into: &out)
            }
        }
    }

    private func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || (b >= 0x09 && b <= 0x0D)
    }

    private func appendASCII(_ literal: StaticString, into out: inout [UInt8]) {
        literal.withUTF8Buffer { out.append(contentsOf: $0) }
    }

    private func appendUTF8(_ text: String, into out: inout [UInt8]) {
        var copy = text
        copy.withUTF8 { out.append(contentsOf: $0) }
    }

    private func appendString(_ text: String, into out: inout [UInt8]) {
        var copy = text
        copy.withUTF8 { out.append(contentsOf: $0) }
    }
}
