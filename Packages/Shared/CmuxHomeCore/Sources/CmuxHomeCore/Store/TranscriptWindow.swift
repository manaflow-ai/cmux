import Foundation

/// The loaded part of one conversation's log: a contiguous, ascending run of
/// messages that ends at the newest message the mirror has seen.
public struct TranscriptWindow: Hashable, Sendable {
    public private(set) var messages: [Message]
    /// True once `history` returned everything before the first message.
    public var reachedStart: Bool

    public init(messages: [Message] = [], reachedStart: Bool = false) {
        self.messages = messages.sorted { $0.seq < $1.seq }
        self.reachedStart = reachedStart || (self.messages.first?.seq ?? 1) <= 1
    }

    /// An empty window that buffers events until the first page arrives.
    static func loading() -> TranscriptWindow {
        var window = TranscriptWindow()
        window.reachedStart = false
        return window
    }

    public var firstSeq: Seq? { messages.first?.seq }
    public var lastSeq: Seq? { messages.last?.seq }

    /// Old caches folded the parent into the thread root. The newest
    /// snapshot may have advanced or been capped by the cloud source.
    /// Group only retained, unresolved CLI replies into 50-row reads.
    func missingThreadEvidence(before first: Seq) -> [(before: Seq, limit: Int)] {
        let candidates = messages.lazy.filter { row in
            guard row.seq < first, row.hasExplicitThreadRoot == nil, row.replyTo != nil, row.threadRoot != nil else { return false }
            let key = row.clientMessageID.rawValue
            return key.utf8.count == 36 && key.hasPrefix("cli-") &&
                key.dropFirst(4).allSatisfy { $0.isASCII && $0.isHexDigit }
        }
        var pages: [(before: Seq, limit: Int)] = []
        for row in candidates.reversed() {
            if let last = pages.last, last.before - row.seq <= 50 {
                pages[pages.count - 1].limit = Int(last.before - row.seq)
            } else {
                pages.append((row.seq + 1, 1))
            }
        }
        return pages
    }

    /// Applies a committed or updated message. Returns false when the message
    /// is newer than lastSeq + 1 (a gap: refetch the tail).
    mutating func apply(_ message: Message) -> Bool {
        if let index = messages.lastIndex(where: { $0.seq == message.seq }) {
            messages[index] = message
            return true
        }
        guard let last = lastSeq else {
            messages = [message]
            return true
        }
        if message.seq == last + 1 {
            messages.append(message)
            return true
        }
        if message.seq < (firstSeq ?? 0) { return true } // older than the window: not loaded, ignore
        return message.seq <= last
    }

    /// Prepends an older page. The page must end right before the window.
    /// Returns false (and changes nothing) when it does not join.
    @discardableResult
    mutating func prepend(_ older: [Message], reachedStart: Bool) -> Bool {
        let first = firstSeq ?? .max
        let fresh = older.filter { $0.seq < first }.sorted { $0.seq < $1.seq }
        if let last = fresh.last?.seq, first != .max, last != first - 1 { return false }
        messages.insert(contentsOf: fresh, at: 0)
        self.reachedStart = reachedStart || (messages.first?.seq ?? 1) <= 1
        return true
    }

    /// Replaces the window with a fetched tail. Buffered messages newer than
    /// the page and loaded history right before it are kept. Returns false
    /// when buffered newer messages do not join the page (a hole: refetch).
    /// One past the page's end but written before its last message is left
    /// from a rolled-back history (a moved chat reuses seqs), so it goes.
    mutating func adopt(page: [Message]) -> Bool {
        let sorted = page.sorted { $0.seq < $1.seq }
        guard let pageFirst = sorted.first?.seq, let pageLast = sorted.last?.seq,
              let pageLastAt = sorted.last?.createdAt else {
            if messages.isEmpty { reachedStart = true }
            return true
        }
        let newer = messages.filter { $0.seq > pageLast && $0.createdAt >= pageLastAt }
        let joins = newer.first.map { $0.seq == pageLast + 1 } ?? true
        let older = messages.filter { $0.seq < pageFirst }
        let keepOlder = older.last.map { $0.seq == pageFirst - 1 } ?? false
        let start = keepOlder ? reachedStart : pageFirst <= 1
        messages = (keepOlder ? older : []) + sorted + (joins ? newer : [])
        reachedStart = start
        return joins
    }

    func message(clientID key: IdempotencyKey) -> Message? {
        messages.last { $0.clientMessageID == key }
    }
}
