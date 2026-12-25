import Foundation

/// What Search All Windows looks through, read once when it opens: every
/// tab's title and place, every terminal's history and screen (from its
/// daemon, on any machine), and the transcript of each Claude Code or Codex
/// session in a terminal on this Mac. Each keystroke searches this copy off
/// the main actor, so typing never reads a daemon or a file.
package nonisolated struct GlobalSearchCorpus: Sendable {
    /// One tab to search, as the main actor describes it.
    package nonisolated struct Source: Sendable {
        package let tabID: String
        /// The tab's title, its workspace's name and a browser's address.
        package let title: String
        package let terminal: (@Sendable () async -> [String]?)?
        package let agent: AgentTranscriptText.Session?
        /// A terminal whose daemon is not connected: searched by title, counted as not read.
        package var disconnected = false
        /// Read from this Mac (its daemon or transcript file): read before other machines' terminals.
        package var local = true

        package init(tabID: String, title: String, terminal: (@Sendable () async -> [String]?)?, agent: AgentTranscriptText.Session?,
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
        /// Lowercased view of `lines` (computed lazily; searching scans `flatBuffer` directly).
        package var lowered: [String] { lines.map { $0.lowercased() } }

        /// Contiguous NUL-delimited ASCII-lowercased bytes for all flat-ASCII-safe lines.
        let flatBuffer: [UInt8]
        /// Byte offset of each flat line in `flatBuffer`, plus sentinel `flatBuffer.count`.
        let flatStarts: [UInt32]
        /// Original index in `lines` for each flat slot (strictly increasing).
        let flatLineIndices: [Int32]
        /// Non-flat-ASCII lines (Unicode, CR, or NUL) paired with their lowercased `String`.
        let unicodeLines: [(index: Int, lowered: String)]

        package init(origin: Origin, lines raw: [String]) {
            self.origin = origin
            var trimmedLines: [String] = []
            trimmedLines.reserveCapacity(raw.count)
            var flatBuffer: [UInt8] = []
            var flatStarts: [UInt32] = []
            var flatLineIndices: [Int32] = []
            var unicodeLines: [(index: Int, lowered: String)] = []

            var estimatedBytes = 0
            for rawLine in raw { estimatedBytes += rawLine.utf8.count + 1 }
            flatBuffer.reserveCapacity(min(estimatedBytes, 64 * 1024 * 1024))
            flatStarts.reserveCapacity(raw.count + 1)
            flatLineIndices.reserveCapacity(raw.count)

            for rawLine in raw {
                let trimmed = GlobalSearchText.trimWhitespaces(rawLine)
                guard !trimmed.isEmpty else { continue }
                let lineIndex = trimmedLines.count
                trimmedLines.append(trimmed)

                var copy = trimmed
                let startOffset = flatBuffer.count
                let appendedFlat: Bool = copy.withUTF8 { buf in
                    guard startOffset < Int(UInt32.max) - buf.count - 1 else { return false }
                    for b in buf {
                        if b >= 0x80 || b == 0 || b == 0x0D { return false }
                    }
                    flatStarts.append(UInt32(startOffset))
                    flatLineIndices.append(Int32(lineIndex))
                    for i in 0..<buf.count {
                        flatBuffer.append(GlobalSearchText.lowerASCII(buf[i]))
                    }
                    flatBuffer.append(0)
                    return true
                }
                if !appendedFlat {
                    unicodeLines.append((lineIndex, trimmed.lowercased()))
                }
            }
            flatStarts.append(UInt32(flatBuffer.count))

            self.lines = trimmedLines
            self.flatBuffer = flatBuffer
            self.flatStarts = flatStarts
            self.flatLineIndices = flatLineIndices
            self.unicodeLines = unicodeLines
        }
    }

    package nonisolated struct Document: Sendable {
        package let tabID: String
        package let title: String
        package let loweredTitle: String
        let titleIsFlatASCII: Bool
        /// The transcript first: its text is what was said, a TUI's history is redraws.
        package let texts: [Content]

        init(tabID: String, title: String, loweredTitle: String, titleIsFlatASCII: Bool, texts: [Content]) {
            self.tabID = tabID
            self.title = title
            self.loweredTitle = loweredTitle
            self.titleIsFlatASCII = titleIsFlatASCII
            self.texts = texts
        }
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

    package var documents: [Document] = []
    /// Terminals whose text could not be read.
    package var unreadable = 0

    /// Rows shown in all.
    package static let limit = 200

    package static func words(_ query: String) -> [String] {
        var copy = query
        let fast: [String]? = copy.withUTF8 { buf in
            guard GlobalSearchText.isASCII(buf) else { return nil }
            var result: [String] = []
            let count = buf.count
            var i = 0
            while i < count {
                while i < count, GlobalSearchText.isASCIIWhitespace(buf[i]) { i += 1 }
                if i >= count { break }
                let start = i
                var hasUpper = false
                while i < count, !GlobalSearchText.isASCIIWhitespace(buf[i]) {
                    let b = buf[i]
                    if b >= 0x41 && b <= 0x5A { hasUpper = true }
                    i += 1
                }
                let len = i - start
                if !hasUpper {
                    if start == 0 && i == count {
                        result.append(query)
                    } else {
                        result.append(String(decoding: UnsafeBufferPointer(rebasing: buf[start..<i]), as: UTF8.self))
                    }
                } else {
                    result.append(String(unsafeUninitializedCapacity: len) { out in
                        for k in 0..<len { out[k] = GlobalSearchText.lowerASCII(buf[start + k]) }
                        return len
                    })
                }
            }
            return result
        }
        return fast ?? query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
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
        documents = sources.map { source in
            let lowered = GlobalSearchText.fastLowercased(source.title)
            return Document(tabID: source.tabID, title: source.title, loweredTitle: lowered.lowered,
                            titleIsFlatASCII: lowered.isFlatASCII, texts: [])
        }
        unreadable = sources.count(where: \.disconnected)
    }

    /// The corpus with `read`'s text in its source's place.
    package mutating func apply(_ read: Read) {
        guard documents.indices.contains(read.index) else { return }
        let document = documents[read.index]
        documents[read.index] = Document(tabID: document.tabID, title: document.title, loweredTitle: document.loweredTitle,
                                         titleIsFlatASCII: document.titleIsFlatASCII, texts: read.texts)
        if read.unreadable { unreadable += 1 }
    }

    /// Terminals read at once, so a search does not flood daemon connections.
    package static let concurrentTerminalReads = 8

    /// Reads every source: terminals `concurrentTerminalReads` at
    /// a time, transcripts alongside. A cancelled task stops queueing reads.
    @concurrent package static func load(
        _ sources: [Source],
        transcript: @escaping @Sendable (AgentTranscriptText.Session) async -> [String]? = transcriptLines(of:)
    ) async -> GlobalSearchCorpus {
        var corpus = GlobalSearchCorpus(titles: sources)
        for await done in reads(sources, transcript: transcript) { corpus.apply(done) }
        return corpus
    }

    /// Each source's text as soon as it is read, in the order the reads end: terminals
    /// `concurrentTerminalReads` at a time, transcripts alongside, sources on this
    /// Mac first (a slow machine's daemon never holds up the others). Sources with nothing to
    /// read yield nothing. Ending the stream (its consumer cancelled) stops queueing reads.
    package static func reads(
        _ sources: [Source],
        transcript: @escaping @Sendable (AgentTranscriptText.Session) async -> [String]? = transcriptLines(of:)
    ) -> AsyncStream<Read> {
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
                            if let lines = await terminal() {
                                found.append(Content(origin: .terminal, lines: lines))
                            } else {
                                unreadable = true
                            }
                        }
                        return Read(index: index, texts: found, unreadable: unreadable)
                    }
                    return true
                }
                for _ in 0..<concurrentTerminalReads {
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
}
