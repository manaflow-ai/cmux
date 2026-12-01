import CCmuxPaletteRankerFFI
import CmuxNextCompat
import Foundation

/// What Search All Windows looks through, read once when it opens: every
/// tab's title and place, every terminal's history and screen (from its
/// daemon, on any machine), and the transcript of each Claude Code or Codex
/// session in a terminal on this Mac. Each keystroke searches this copy off
/// the main actor, so typing never reads a daemon or a file.
///
/// The search runs in Rust (cmux-palette-ranker `global_search`, RFD 0199 section 9): each
/// text is held there once as packed lowercased bytes with a byte search, and a query that
/// extends the previous one tests only the lines that one still reached. Before, every key
/// tested every line of every tab: up to 1.2M lines at 50 agent tabs, however much of the query
/// was typed already. A read landing (`apply`) drops only its own tab's reach.
package nonisolated struct GlobalSearchCorpus: Sendable {
    /// One tab to search, as the main actor describes it.
    package nonisolated struct Source: Sendable {
        package let tabID: String
        /// The tab's title, its workspace's name and a browser's address.
        package let title: String
        package let terminal: TerminalTextSearch.Target?
        package let agent: AgentTranscriptText.Session?
        /// A terminal whose daemon is not connected: searched by title, counted as not read.
        package var disconnected = false
        /// Read from this Mac (its daemon or transcript file): read before other machines' terminals.
        package var local = true

        package init(tabID: String, title: String, terminal: TerminalTextSearch.Target?, agent: AgentTranscriptText.Session?,
                     disconnected: Bool = false, local: Bool = true) {
            self.tabID = tabID
            self.title = title
            self.terminal = terminal
            self.agent = agent
            self.disconnected = disconnected
            self.local = local
        }
    }

    /// Where a content match was found.
    package nonisolated enum Origin: Sendable, Equatable {
        case terminal
        /// The agent session's transcript (`claude`, `codex`).
        case transcript(String)
    }

    package nonisolated struct Content: Sendable {
        package let origin: Origin
        /// Non-empty trimmed lines, oldest first.
        package let lines: [String]
        /// `lines` as the JSON array the Rust corpus reads, made where the text is read (off the main actor).
        let encoded: Data

        package init(origin: Origin, lines raw: [String]) {
            self.origin = origin
            let lines = raw.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            self.lines = lines
            encoded = (try? JSONEncoder().encode(lines)) ?? Data("[]".utf8)
        }
    }

    package nonisolated struct Document: Sendable {
        package let tabID: String
        package let title: String
        package let loweredTitle: String
        /// The transcript first: its text is what was said, a TUI's history is redraws.
        package let texts: [Content]
    }

    /// One tab's match.
    package nonisolated struct Hit: Sendable, Equatable {
        package let tabID: String
        /// The newest line with the query's words, nil when the title alone matched.
        package let line: String?
        package let origin: Origin?
        /// Matching lines in all of the tab's text.
        package let count: Int
        package let titleMatched: Bool

        package init(tabID: String, line: String?, origin: Origin?, count: Int, titleMatched: Bool) {
            self.tabID = tabID
            self.line = line
            self.origin = origin
            self.count = count
            self.titleMatched = titleMatched
        }
    }

    /// The tabs, their text and the Rust corpus that searches them, shared by this value's copies.
    private let index: Index

    package var documents: [Document] { index.documents }
    /// Terminals whose text could not be read.
    package var unreadable: Int { index.unreadable }

    /// Rows shown in all.
    package static let limit = 200

    package static func words(_ query: String) -> [String] {
        query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// A transcript's lines with this process's environment: `load`'s default reader, a named
    /// function because an async closure literal as a parameter default can corrupt the heap (cx-bsue).
    @concurrent package static func transcriptLines(of session: AgentTranscriptText.Session) async -> [String]? {
        await AgentTranscriptText.lines(of: session)
    }

    /// One source's text, as `reads` delivers it.
    package nonisolated struct Read: Sendable {
        package let index: Int
        package let texts: [Content]
        package let unreadable: Bool

        package init(index: Int, texts: [Content], unreadable: Bool) {
            self.index = index
            self.texts = texts
            self.unreadable = unreadable
        }
    }

    package init() {
        index = Index(documents: [], unreadable: 0)
    }

    /// Every source with its title and no text yet: what a search finds before any read lands.
    package init(titles sources: [Source]) {
        index = Index(documents: sources.map { Document(tabID: $0.tabID, title: $0.title, loweredTitle: $0.title.lowercased(), texts: []) },
                      unreadable: sources.count(where: \.disconnected))
    }

    /// The corpus with `read`'s text in its source's place. Cheap (the main actor calls it as
    /// each read lands): the Rust corpus takes the text at the next search, off the main actor.
    package mutating func apply(_ read: Read) {
        index.apply(read)
    }

    /// Reads every source: terminals `TerminalTextSearch.concurrentReads` at
    /// a time, transcripts alongside. A cancelled task stops queueing reads.
    @concurrent package static func load(
        _ sources: [Source],
        read: @escaping @Sendable (TerminalTextSearch.Target) async -> [String]? = TerminalTextSearch.lines(of:),
        transcript: @escaping @Sendable (AgentTranscriptText.Session) async -> [String]? = transcriptLines(of:)
    ) async -> GlobalSearchCorpus {
        var corpus = GlobalSearchCorpus(titles: sources)
        for await done in reads(sources, read: read, transcript: transcript) { corpus.apply(done) }
        return corpus
    }

    /// Each source's text as soon as it is read, in the order the reads end: terminals
    /// `TerminalTextSearch.concurrentReads` at a time, transcripts alongside, sources on this
    /// Mac first (a slow machine's daemon never holds up the others). Sources with nothing to
    /// read yield nothing. Ending the stream (its consumer cancelled) stops queueing reads.
    package static func reads(
        _ sources: [Source],
        read: @escaping @Sendable (TerminalTextSearch.Target) async -> [String]? = TerminalTextSearch.lines(of:),
        transcript: @escaping @Sendable (AgentTranscriptText.Session) async -> [String]? = transcriptLines(of:)
    ) -> AsyncStream<Read> {
        // One read per source at most: the buffer never drops one.
        let (stream, continuation) = AsyncStream.makeStream(of: Read.self, bufferingPolicy: .bufferingOldest(max(1, sources.count)))
        // task-owner: the stream's consumer; onTermination cancels it, which stops queueing reads.
        let task = Task {
            await withTaskGroup(of: Read.self) { group in
                let ordered = sources.indices.filter { sources[$0].terminal != nil || sources[$0].agent != nil }
                    .sorted { (sources[$0].local ? 0 : 1, $0) < (sources[$1].local ? 0 : 1, $1) }
                var queue = ordered.makeIterator()
                func next() -> Bool {
                    guard let index = queue.next() else { return false }
                    let source = sources[index]
                    group.addTask {
                        var found: [Content] = []
                        if let agent = source.agent, let lines = await transcript(agent) {
                            found.append(Content(origin: .transcript(agent.harness), lines: lines))
                        }
                        var unreadable = false
                        if let terminal = source.terminal {
                            if let lines = await read(terminal) {
                                found.append(Content(origin: .terminal, lines: lines))
                            } else {
                                unreadable = true
                            }
                        }
                        return Read(index: index, texts: found, unreadable: unreadable)
                    }
                    return true
                }
                for _ in 0..<TerminalTextSearch.concurrentReads {
                    guard next() else { break }
                }
                for await done in group {
                    continuation.yield(done)
                    if !Task.isCancelled { _ = next() }
                }
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    /// The tabs matching every word, at most `limit`: a word may match the
    /// title and the rest one line of the tab's text. Tabs whose title
    /// holds every word come first, then the others in source order.
    /// `linesScanned`: the lines this query tested (a query extending the previous one tests
    /// only the lines that one reached).
    @concurrent package func hits(_ words: [String], limit: Int = GlobalSearchCorpus.limit) async
        -> (hits: [Hit], limited: Bool, linesScanned: Int) {
        guard !words.isEmpty, !Task.isCancelled else { return ([], false, 0) }
        return index.hits(words, limit: limit)
    }

    /// `line` cut to about `before` characters ahead of the first word and
    /// `after` from it, with an ellipsis where it was cut.
    package static func snippet(_ line: String, words: [String], before: Int = 48, after: Int = 110) -> String {
        guard let word = words.first(where: { line.range(of: $0, options: .caseInsensitive) != nil }),
              let range = line.range(of: word, options: .caseInsensitive) else {
            return line.count > before + after ? String(line.prefix(before + after)) + "…" : line
        }
        let start = line.index(range.lowerBound, offsetBy: -before, limitedBy: line.startIndex) ?? line.startIndex
        let end = line.index(range.lowerBound, offsetBy: after, limitedBy: line.endIndex) ?? line.endIndex
        return (start > line.startIndex ? "…" : "") + line[start..<end] + (end < line.endIndex ? "…" : "")
    }

    /// The word Find highlights: the first query word in the line, as typed there.
    package static func needle(in line: String, words: [String]) -> String {
        guard let word = words.first(where: { line.range(of: $0, options: .caseInsensitive) != nil }) ?? words.first else { return "" }
        guard let range = line.range(of: word, options: .caseInsensitive) else { return word }
        return String(line[range])
    }
}

extension GlobalSearchCorpus {
    /// The Rust corpus (`cmux_global_search_*`) and the Swift text it maps answers back to.
    /// Searches are serialized by `searchLock`; `apply` takes only `state`'s lock, so a read
    /// landing on the main actor never waits for a search. A search takes the pending texts and
    /// the documents in one step under its own lock, so the Rust corpus and the documents it
    /// maps to are always the same text.
    // crash-allow: the Rust handle is used only under `searchLock`; the rest is in a Mutex.
    nonisolated final class Index: @unchecked Sendable {
        nonisolated private struct State {
            var documents: [Document]
            var unreadable: Int
            /// Tabs whose text landed since the last search: the Rust corpus takes them then.
            var pending: Set<Int> = []
        }

        private let state: Mutex<State>
        private let searchLock = Mutex(())
        // crash-allow: used only under `searchLock`.
        nonisolated(unsafe) private let handle: OpaquePointer?

        init(documents: [Document], unreadable: Int) {
            state = Mutex(State(documents: documents, unreadable: unreadable))
            let titles = (try? JSONEncoder().encode(documents.map(\.title))) ?? Data("[]".utf8)
            handle = titles.withUnsafeBytes { bytes in
                cmux_global_search_new(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
            }
        }

        deinit {
            if let handle { cmux_global_search_free(handle) }
        }

        var documents: [Document] { state.withLock { $0.documents } }
        var unreadable: Int { state.withLock { $0.unreadable } }

        func apply(_ read: Read) {
            state.withLock { state in
                guard state.documents.indices.contains(read.index) else { return }
                let document = state.documents[read.index]
                state.documents[read.index] = Document(tabID: document.tabID, title: document.title,
                                                       loweredTitle: document.loweredTitle, texts: read.texts)
                state.pending.insert(read.index)
                if read.unreadable { state.unreadable += 1 }
            }
        }

        nonisolated private struct Answer: Decodable {
            nonisolated struct Found: Decodable {
                let document: Int
                let text: Int?
                let line: Int?
                let count: Int
                let titleMatched: Bool
            }

            let hits: [Found]
            let limited: Bool
            let linesScanned: Int
        }

        func hits(_ words: [String], limit: Int) -> (hits: [Hit], limited: Bool, linesScanned: Int) {
            searchLock.withLock { _ -> (hits: [Hit], limited: Bool, linesScanned: Int) in
                // A newer key cancelled this one while it waited for the lock: let that one run.
                guard !Task.isCancelled, let handle else { return ([], false, 0) }
                let (documents, landed) = state.withLock { state -> ([Document], [Int]) in
                    let landed = state.pending.sorted()
                    state.pending = []
                    return (state.documents, landed)
                }
                for document in landed where documents.indices.contains(document) {
                    var texts = Data("[".utf8)
                    for (offset, text) in documents[document].texts.enumerated() {
                        if offset > 0 { texts.append(UInt8(ascii: ",")) }
                        texts.append(text.encoded)
                    }
                    texts.append(UInt8(ascii: "]"))
                    _ = texts.withUnsafeBytes { bytes in
                        cmux_global_search_apply(handle, document, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
                    }
                }
                // Query words hold no whitespace, so the Rust side splits this back into `words`.
                let query = Data(words.joined(separator: " ").utf8)
                var response: UnsafePointer<UInt8>?
                var responseLength = 0
                let code = query.withUnsafeBytes { bytes in
                    cmux_global_search_hits(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, max(0, limit),
                                            &response, &responseLength)
                }
                guard code == CMUX_PALETTE_RANKER_OK, let response,
                      let answer = try? JSONDecoder().decode(Answer.self, from: Data(bytes: response, count: responseLength)) else {
                    return ([], false, 0)
                }
                let hits = answer.hits.compactMap { found -> Hit? in
                    guard documents.indices.contains(found.document) else { return nil }
                    let document = documents[found.document]
                    var line: String?
                    var origin: Origin?
                    if let text = found.text, let index = found.line, document.texts.indices.contains(text),
                       document.texts[text].lines.indices.contains(index) {
                        line = document.texts[text].lines[index]
                        origin = document.texts[text].origin
                    }
                    return Hit(tabID: document.tabID, line: line, origin: origin, count: found.count, titleMatched: found.titleMatched)
                }
                return (hits, answer.limited, answer.linesScanned)
            }
        }
    }
}
