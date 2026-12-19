package import CmuxNextDaemon
import Foundation

/// What Search All Windows looks through, read once when it opens: every
/// tab's title and place, every terminal's history and screen (from its
/// daemon, on any machine), the transcript of each Claude Code or Codex
/// session in a terminal on this Mac, each loaded browser page's text and
/// each markdown or code file tab's file. Each keystroke searches this copy off
/// the main actor, so typing never reads a daemon or a file.
package nonisolated struct GlobalSearchCorpus: Sendable {
    /// One tab to search, as the main actor describes it.
    package nonisolated struct Source: Sendable {
        package let tabID: String
        /// The tab's title, its workspace's name and a browser's address.
        package let title: String
        package let terminal: TerminalTextSearch.Target?
        package let agent: AgentTranscriptText.Session?
        /// Other text the tab shows: a browser page's text, a file tab's file.
        package var texts: [TextSource] = []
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
        /// A browser page's text.
        case page
        /// A markdown or code file tab's file.
        case file

        /// Find in the tab shows this text: a terminal's, a page's or a file's (not a transcript's,
        /// whose lines a TUI drew differently or never).
        package var findable: Bool {
            switch self {
            case .terminal, .page, .file: true
            case .transcript: false
            }
        }
    }

    /// One more text of a tab and how to read it (on the main actor when the reader needs it).
    package nonisolated struct TextSource: Sendable {
        package let origin: Origin
        package let read: @Sendable () async -> [String]?

        package init(origin: Origin, read: @escaping @Sendable () async -> [String]?) {
            self.origin = origin
            self.read = read
        }
    }

    /// A loaded page's text: `evaluate` runs `pageTextScript` (isolated world, no gesture) and answers its string.
    package static func pageText(_ evaluate: @escaping @Sendable (String) async -> String?) -> TextSource {
        TextSource(origin: .page) { await evaluate(pageTextScript).map(lines) }
    }

    /// A file tab's file as its machine has it saved: `read` answers its text.
    package static func fileText(_ read: @escaping @Sendable () async -> String?) -> TextSource {
        TextSource(origin: .file) { await read().map(lines) }
    }

    /// A page's visible text, as classic's index read it (400,000 characters at most).
    package static let pageTextScript = "(() => { const b = document.body; return b ? String(b.innerText || '').slice(0, 400000) : ''; })()"

    /// `items` with those of `first` (the active window's workspace) at the front, the rest in their order.
    package static func ordered<T>(_ items: [T], first: String?, id: (T) -> String) -> [T] {
        guard let first else { return items }
        return items.filter { id($0) == first } + items.filter { id($0) != first }
    }

    /// The text a title match looks in: the tab's shown title, its workspace's name, and a
    /// browser's address. Not a terminal's folder (the shown title of one its shell has not
    /// titled): one folder word would match every terminal opened there.
    @MainActor package static func titleText(_ title: String, of tab: TabModel, in workspace: WorkspaceModel) -> String {
        let name = tab.agentSession == nil && (tab.kind == .pty || tab.kind == .remoteTerminal) ? tab.displayTitle : title
        return [name, workspace.displayName, tab.kind == .browser ? tab.url : nil].compactMap { $0 }.joined(separator: " ")
    }

    /// A tab row's symbol: a browser's globe, a chat's bubble, a file tab's page, else a terminal.
    package static func symbol(browser: Bool, chat: Bool, of source: Source) -> String {
        browser ? "globe" : chat ? "bubble.left" : source.texts.contains { $0.origin == .file } ? "doc.text" : "terminal"
    }

    /// A page or file read that takes longer is left out (the page is busy, the machine slow).
    package static let textTimeout: Duration = .seconds(2)
    /// Lines kept per page or file: a 50 MB log never becomes the whole search.
    package static let maxTextLines = 20_000

    /// `text` as lines, at most `maxTextLines` of its first.
    package static func lines(_ text: String) -> [String] {
        var lines: [String] = []
        text.enumerateLines { line, stop in
            lines.append(line)
            if lines.count >= maxTextLines { stop = true }
        }
        return lines
    }

    /// `read`'s lines, or nil when it takes longer than `timeout`. Never joins a late read (a page
    /// that ignores cancellation), unlike a task group: its answer goes to a finished stream.
    package static func reading(_ read: @escaping @Sendable () async -> [String]?,
                                timeout: Duration = textTimeout) async -> [String]? {
        let (answers, sink) = AsyncStream.makeStream(of: [String]?.self)
        // task-owner: the read; its late answer goes to a finished stream.
        let work = Task { sink.yield(await read()); sink.finish() }
        // task-owner: the read's deadline; cancelled by the answer.
        let deadline = Task {
            // wakeup-allow: one-shot deadline of one bounded read
            try? await Task.sleep(for: timeout)
            sink.yield(nil)
            sink.finish()
        }
        var first: [String]?
        for await answer in answers { first = answer; break }
        deadline.cancel()
        if first == nil { work.cancel() }
        return first
    }

    package nonisolated struct Content: Sendable {
        package let origin: Origin
        /// Non-empty trimmed lines, oldest first.
        package let lines: [String]
        package let lowered: [String]

        package init(origin: Origin, lines raw: [String]) {
            self.origin = origin
            let lines = raw.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            self.lines = lines
            lowered = lines.map { $0.lowercased() }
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
        /// How well it matches (`score(line:title:words:count:titleMatched:)`): higher first.
        package var score: Int

        package init(tabID: String, line: String?, origin: Origin?, count: Int, titleMatched: Bool, score: Int = 0) {
            self.tabID = tabID
            self.line = line
            self.origin = origin
            self.count = count
            self.titleMatched = titleMatched
            self.score = score
        }
    }

    package var documents: [Document] = []
    /// Terminals whose text could not be read.
    package var unreadable = 0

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

    package init() {}

    /// Every source with its title and no text yet: what a search finds before any read lands.
    package init(titles sources: [Source]) {
        documents = sources.map { Document(tabID: $0.tabID, title: $0.title, loweredTitle: $0.title.lowercased(), texts: []) }
        unreadable = sources.count(where: \.disconnected)
    }

    /// The corpus with `read`'s text in its source's place.
    package mutating func apply(_ read: Read) {
        guard documents.indices.contains(read.index) else { return }
        let document = documents[read.index]
        documents[read.index] = Document(tabID: document.tabID, title: document.title, loweredTitle: document.loweredTitle,
                                         texts: read.texts)
        if read.unreadable { unreadable += 1 }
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
                let ordered = sources.indices.filter { sources[$0].terminal != nil || sources[$0].agent != nil || !sources[$0].texts.isEmpty }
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
                        for text in source.texts {
                            if let lines = await reading(text.read) { found.append(Content(origin: text.origin, lines: lines)) }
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
    /// title and the rest one line of the tab's text. Best first by `score`
    /// (title, whole words, the typed phrase, how often), ties in source order.
    @concurrent package func hits(_ words: [String], limit: Int = GlobalSearchCorpus.limit) async -> (hits: [Hit], limited: Bool) {
        guard !words.isEmpty else { return ([], false) }
        var all: [Hit] = []
        for document in documents {
            if Task.isCancelled { break }
            let remaining = words.filter { !document.loweredTitle.contains($0) }
            var best: (line: String, lowered: String, origin: Origin)?
            var count = 0
            for text in document.texts {
                let needs = remaining.isEmpty ? words : remaining
                for index in text.lowered.indices.reversed() where needs.allSatisfy({ text.lowered[index].contains($0) }) {
                    if best == nil { best = (text.lines[index], text.lowered[index], text.origin) }
                    count += 1
                }
            }
            let titleMatched = remaining.isEmpty
            guard titleMatched || best != nil else { continue }
            let score = Self.score(line: best?.lowered, title: document.loweredTitle, words: words, count: count,
                                   titleMatched: titleMatched)
            all.append(Hit(tabID: document.tabID, line: best?.line, origin: best?.origin, count: count,
                           titleMatched: titleMatched, score: score))
        }
        // A stable sort: equal scores keep source order (the active workspace's tabs first).
        let ranked = all.enumerated().sorted { ($0.element.score, -$0.offset) > ($1.element.score, -$1.offset) }.map(\.element)
        return (Array(ranked.prefix(limit)), ranked.count > limit)
    }

    /// A match's rank, as classic's index weighed its fields: every word in the title counts most,
    /// then each word found whole (or as a word's start) in the title or line over one found
    /// inside a longer word, the typed phrase as typed, then how many lines match (capped).
    package nonisolated static func score(line: String?, title: String, words: [String], count: Int, titleMatched: Bool) -> Int {
        var score = titleMatched ? 1_000 : 0
        for word in words {
            if startsWord(word, in: title) { score += 60 } else if let line, startsWord(word, in: line) { score += 40 }
        }
        if words.count > 1 {
            let phrase = words.joined(separator: " ")
            if title.contains(phrase) || line?.contains(phrase) == true { score += 80 }
        }
        return score + min(count, 20)
    }

    /// `word` occurs in `text` (both lowercased) at the start of a word.
    package nonisolated static func startsWord(_ word: String, in text: String) -> Bool {
        var from = text.startIndex
        while let range = text.range(of: word, range: from..<text.endIndex) {
            if range.lowerBound == text.startIndex { return true }
            let before = text[text.index(before: range.lowerBound)]
            if !(before.isLetter || before.isNumber) { return true }
            from = text.index(after: range.lowerBound)
        }
        return false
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
