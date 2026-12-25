import CmuxAgentBrands
public import Foundation

/// One chat or conversation match surfaced by Search All Windows (⌥⌘F) alongside
/// open terminal and tab matches: indexed harness chats (`AcpmuxChatWindows` / `ChatText`),
/// acpmux agent sessions (`_acpmux/session_search`, local + connected peers, open + closed + evicted),
/// and Home / Chief conversations.
public nonisolated struct GlobalSearchChatHit: Equatable, Sendable {
    public nonisolated enum Target: Equatable, Sendable {
        case agentChat(key: String, reveal: String?)
        case agentSession(sessionID: String, host: String?, reveal: String?)
        case homeConversation(id: String)
    }

    /// Snapshot of one loaded Home message for in-memory search (covers both Local and Cloud Chief).
    public nonisolated struct HomeMessage: Equatable, Sendable {
        public let text: String
        public let createdAt: Date

        public init(text: String, createdAt: Date) {
            self.text = text
            self.createdAt = createdAt
        }
    }

    public let id: String
    /// Matching message snippet (nil when only the chat's title matched).
    public let line: String?
    /// Chat or conversation display title.
    public let title: String
    /// Harness id (`claude`, `codex`, `antigravity`, …); nil for Home conversations.
    public let harness: String?
    /// Peer/machine display name when the chat lives on another machine; nil for this Mac.
    public let host: String?
    public let matches: Int
    public let isAnswer: Bool
    /// Live acpmux session id (for matching against open agent chat tabs and deduplicating).
    public let sessionID: String?
    /// External harness session id (for matching against open tabs and deduplicating with `ChatText`).
    public let agentSessionID: String?
    public let target: Target

    public init(id: String, line: String?, title: String, harness: String?, host: String?, matches: Int,
                isAnswer: Bool, sessionID: String?, agentSessionID: String?, target: Target) {
        self.id = id
        self.line = line
        self.title = title
        self.harness = harness
        self.host = host
        self.matches = matches
        self.isAnswer = isAnswer
        self.sessionID = sessionID
        self.agentSessionID = agentSessionID
        self.target = target
    }

    public var revealTurn: String? {
        switch target {
        case .agentChat(_, let reveal), .agentSession(_, _, let reveal): reveal
        case .homeConversation: nil
        }
    }
}

/// Live chat-search providers and pure merge/streaming helpers for Search All Windows.
/// Domain logic lives here in `CmuxNextPalette` (`architecture-refactor-DESIGN.md` §4).
@MainActor
public struct GlobalSearchChatSource {
    public nonisolated static let homeFallbackTitle = "Home"

    public struct Labels: Sendable {
        public let prompt: String
        public let show: String
        public let copyLine: String
        public let noMatches: String
        public let limited: @MainActor @Sendable (Int) -> String
        public let unreadable: @MainActor @Sendable (Int) -> String
        public let matches: @MainActor @Sendable (Int) -> String

        public init(prompt: String, show: String, copyLine: String, noMatches: String,
                    limited: @escaping @MainActor @Sendable (Int) -> String,
                    unreadable: @escaping @MainActor @Sendable (Int) -> String,
                    matches: @escaping @MainActor @Sendable (Int) -> String) {
            self.prompt = prompt
            self.show = show
            self.copyLine = copyLine
            self.noMatches = noMatches
            self.limited = limited
            self.unreadable = unreadable
            self.matches = matches
        }
    }

    public struct OpenTab {
        public let tabID: String
        public let title: String
        public let place: String
        public let acpmuxSessionID: String?
        public let harnessSessionID: String?
        public let symbol: String
        public let reveal: @MainActor (_ needle: String?) -> Void
        public let revealChat: @MainActor (_ revealTurn: String?) -> Void

        public init(tabID: String, title: String, place: String, acpmuxSessionID: String?,
                    harnessSessionID: String?, symbol: String,
                    reveal: @escaping @MainActor (_ needle: String?) -> Void,
                    revealChat: @escaping @MainActor (_ revealTurn: String?) -> Void) {
            self.tabID = tabID
            self.title = title
            self.place = place
            self.acpmuxSessionID = acpmuxSessionID
            self.harnessSessionID = harnessSessionID
            self.symbol = symbol
            self.reveal = reveal
            self.revealChat = revealChat
        }
    }

    public let searchIndexedChats: @MainActor (_ query: String) -> AsyncStream<[GlobalSearchChatHit]>
    public let searchSessions: @Sendable (_ query: String) async -> [GlobalSearchChatHit]
    public let searchHome: @MainActor (_ query: String) async -> [GlobalSearchChatHit]
    public let open: @MainActor (GlobalSearchChatHit.Target) -> Void
    public let release: @MainActor () -> Void

    public init(searchIndexedChats: @escaping @MainActor (_ query: String) -> AsyncStream<[GlobalSearchChatHit]>,
                searchSessions: @escaping @Sendable (_ query: String) async -> [GlobalSearchChatHit],
                searchHome: @escaping @MainActor (_ query: String) async -> [GlobalSearchChatHit],
                open: @escaping @MainActor (GlobalSearchChatHit.Target) -> Void,
                release: @escaping @MainActor () -> Void) {
        self.searchIndexedChats = searchIndexedChats
        self.searchSessions = searchSessions
        self.searchHome = searchHome
        self.open = open
        self.release = release
    }

    public static let empty = GlobalSearchChatSource(
        searchIndexedChats: { _ in AsyncStream { $0.finish() } },
        searchSessions: { _ in [] },
        searchHome: { _ in [] },
        open: { _ in },
        release: {}
    )

    /// The `revealTurn` marker that scrolls an agent chat tab to the newest matching prompt/reply
    /// (`webviews/src/agent-session/acpmux/conversation/saidReveal.ts`).
    public nonisolated static func saidReveal(isAnswer: Bool, query: String) -> String? {
        let trimmed = GlobalSearchText.trimWhitespacesAndNewlines(query)
        guard !trimmed.isEmpty else { return nil }
        return "said:" + (isAnswer ? "answer" : "prompt") + ":" + trimmed
    }

    /// Display name for any agent harness id, using `AgentBrandCatalog` with a clean fallback.
    public nonisolated static func agentName(_ harness: String) -> String {
        let lowered = harness.lowercased()
        if let known = AgentBrandCatalog.agents.first(where: { $0.id == lowered })?.name { return known }
        if lowered == "claude-code" || lowered == "claude" { return "Claude" }
        if lowered == "codex" { return "Codex" }
        guard let first = harness.first else { return "" }
        return first.uppercased() + harness.dropFirst()
    }

    /// Merges hits from acpmux sessions, indexed harness chats, and Home conversations,
    /// deduplicating overlapping sessions so each chat appears once.
    public nonisolated static func merge(sessions: [GlobalSearchChatHit], indexed: [GlobalSearchChatHit],
                                         home: [GlobalSearchChatHit]) -> [GlobalSearchChatHit] {
        var merged: [GlobalSearchChatHit] = []
        var seenSessions = Set<String>()
        var seenHarnessIDs = Set<String>()
        var seenIDs = Set<String>()

        func append(_ hit: GlobalSearchChatHit) {
            guard !seenIDs.contains(hit.id) else { return }
            if let sid = hit.sessionID, !sid.isEmpty, seenSessions.contains(sid) { return }
            if let aid = hit.agentSessionID, !aid.isEmpty, seenHarnessIDs.contains(aid) { return }
            seenIDs.insert(hit.id)
            if let sid = hit.sessionID, !sid.isEmpty { seenSessions.insert(sid) }
            if let aid = hit.agentSessionID, !aid.isEmpty { seenHarnessIDs.insert(aid) }
            merged.append(hit)
        }

        for hit in sessions { append(hit) }
        for hit in indexed { append(hit) }
        for hit in home { append(hit) }
        return merged
    }

    /// Searches already-loaded Home conversation transcripts in memory (covers both Local Chief
    /// and Cloud/Hosted Chief conversations).
    public nonisolated static func searchLoadedHome(transcripts: [String: [GlobalSearchChatHit.HomeMessage]],
                                                    names: [String: String],
                                                    words: [String]) -> [GlobalSearchChatHit] {
        guard !words.isEmpty else { return [] }
        for word in words where word.isEmpty { return [] }

        // Precompute ASCII query bytes once so ASCII messages scan in place with zero allocations.
        var asciiWords: [[UInt8]]? = []
        var hasUpperASCII = false
        for word in words {
            var copy = word
            let bytes: [UInt8]? = copy.withUTF8 { buf in
                for b in buf {
                    if b >= 0x80 || GlobalSearchText.isASCIINewline(b) { return nil }
                    if b >= 0x41 && b <= 0x5A { hasUpperASCII = true }
                }
                return Array(buf)
            }
            if let bytes {
                asciiWords?.append(bytes)
            } else {
                asciiWords = nil
                break
            }
        }
        if asciiWords != nil && hasUpperASCII { return [] }

        var anchorIdx = 0
        if let aw = asciiWords {
            for i in 1..<aw.count where aw[i].count > aw[anchorIdx].count { anchorIdx = i }
        }

        var hits: [(date: Date, hit: GlobalSearchChatHit)] = []
        for (conversationID, items) in transcripts {
            var newestLine: String?
            var newestDate = Date.distantPast
            var count = 0
            for message in items.reversed() {
                guard !message.text.isEmpty else { continue }
                if let aw = asciiWords {
                    var msgCopy = message.text
                    let handled: Bool = msgCopy.withUTF8 { buf in
                        guard GlobalSearchText.isASCII(buf), let base = buf.baseAddress else { return false }
                        let msgLen = buf.count
                        let anchor = aw[anchorIdx]
                        // Fast whole-message reject: if the longest word never appears in the
                        // message, skip without splitting or allocating any lines.
                        let hasAnchor = anchor.withUnsafeBufferPointer { ab in
                            guard let abBase = ab.baseAddress else { return false }
                            return GlobalSearchText.findLoweredNeedleInRawASCII(
                                base: base, length: msgLen, needle: abBase, needleLength: ab.count
                            ) != nil
                        }
                        if !hasAnchor { return true }

                        var i = 0
                        while i < msgLen {
                            while i < msgLen, GlobalSearchText.isASCIINewline(base[i]) { i += 1 }
                            if i >= msgLen { break }
                            let lineStart = i
                            while i < msgLen, !GlobalSearchText.isASCIINewline(base[i]) { i += 1 }
                            var lo = lineStart
                            var hi = i
                            while lo < hi, GlobalSearchText.isASCIIWhitespaceTrim(base[lo]) { lo += 1 }
                            while hi > lo, GlobalSearchText.isASCIIWhitespaceTrim(base[hi - 1]) { hi -= 1 }
                            let lineLen = hi - lo
                            guard lineLen > 0 else { continue }
                            var matched = true
                            for wordBytes in aw {
                                let ok = wordBytes.withUnsafeBufferPointer { wb in
                                    guard let wbBase = wb.baseAddress else { return false }
                                    return GlobalSearchText.findLoweredNeedleInRawASCII(
                                        base: base + lo, length: lineLen, needle: wbBase, needleLength: wb.count
                                    ) != nil
                                }
                                if !ok {
                                    matched = false
                                    break
                                }
                            }
                            if matched {
                                if newestLine == nil {
                                    newestLine = (lo == 0 && hi == msgLen)
                                        ? message.text
                                        : String(decoding: UnsafeBufferPointer(rebasing: buf[lo..<hi]), as: UTF8.self)
                                    newestDate = message.createdAt
                                }
                                count += 1
                            }
                        }
                        return true
                    }
                    if handled { continue }
                }

                for rawLine in message.text.split(whereSeparator: \.isNewline) {
                    let line = GlobalSearchText.trimWhitespaces(String(rawLine))
                    guard !line.isEmpty else { continue }
                    let lowered = line.lowercased()
                    if words.allSatisfy({ lowered.contains($0) }) {
                        if newestLine == nil {
                            newestLine = line
                            newestDate = message.createdAt
                        }
                        count += 1
                    }
                }
            }
            if let line = newestLine {
                let hit = GlobalSearchChatHit(
                    id: "globalSearch.home.\(conversationID)", line: line,
                    title: names[conversationID] ?? Self.homeFallbackTitle, harness: nil, host: nil,
                    matches: count, isAnswer: true, sessionID: nil, agentSessionID: nil,
                    target: .homeConversation(id: conversationID)
                )
                hits.append((newestDate, hit))
            }
        }
        return hits.sorted { $0.date > $1.date }.map(\.hit)
    }

    /// Merges daemon Home search results into in-memory hits, deduplicating by conversation id.
    public nonisolated static func mergeHomeHits(loaded: [GlobalSearchChatHit],
                                                 daemon: [(conversationID: String, text: String, createdAt: Date)],
                                                 names: [String: String]) -> [GlobalSearchChatHit] {
        var byConv: [String: (line: String, count: Int, date: Date)] = [:]
        byConv.reserveCapacity(daemon.count)
        for hit in daemon {
            let text = GlobalSearchText.trimWhitespacesAndNewlines(hit.text)
            guard !text.isEmpty else { continue }
            if let existing = byConv[hit.conversationID] {
                let newer = hit.createdAt > existing.date
                byConv[hit.conversationID] = (newer ? text : existing.line, existing.count + 1, newer ? hit.createdAt : existing.date)
            } else {
                byConv[hit.conversationID] = (text, 1, hit.createdAt)
            }
        }
        var merged = loaded
        var seen = Set<String>()
        seen.reserveCapacity(loaded.count)
        for item in loaded { seen.insert(item.id) }
        for (id, info) in byConv.sorted(by: { $0.value.date > $1.value.date }) {
            let hitID = "globalSearch.home.\(id)"
            guard !seen.contains(hitID) else { continue }
            merged.append(GlobalSearchChatHit(
                id: hitID, line: info.line, title: names[id] ?? Self.homeFallbackTitle,
                harness: nil, host: nil, matches: info.count, isAnswer: true,
                sessionID: nil, agentSessionID: nil, target: .homeConversation(id: id)
            ))
        }
        return merged
    }
}
