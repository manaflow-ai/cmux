public import CmuxNextAgentPane
public import CmuxNextPalette
public import Foundation

/// Live wiring of Search All Windows (⌥⌘F) to acpmux's indexed chats (`ChatText`),
/// cross-session search (`_acpmux/session_search`), and Home conversations.
@MainActor
public struct GlobalSearchChatWiring {
    public nonisolated static let windowID = "globalSearch.chats"
    public nonisolated static let chatLimit = 50
    public nonisolated static let sessionTimeoutMs = 3_000

    /// Inverts `AgentTabStore.adoptions` (`"<harness>:<agentSessionId>" -> tabID`) into `[tabID: agentSessionId]`.
    public nonisolated static func adoptedSessionByTab(_ adoptions: [String: String]?) -> [String: String] {
        guard let adoptions else { return [:] }
        var map: [String: String] = [:]
        for (key, tabID) in adoptions {
            let parts = key.split(separator: ":", maxSplits: 1)
            if parts.count == 2 { map[tabID] = String(parts[1]) }
        }
        return map
    }

    /// Runs local in-memory + daemon Home search and merges the hits per conversation.
    public static func searchHome(
        query: String,
        loaded: () -> (names: [String: String], transcripts: [String: [GlobalSearchChatHit.HomeMessage]]),
        daemon: (String) async -> [(conversationID: String, text: String, createdAt: Date)]
    ) async -> [GlobalSearchChatHit] {
        let words = GlobalSearchCorpus.words(query)
        guard !words.isEmpty else { return [] }
        let snapshot = loaded()
        let hits = GlobalSearchChatSource.searchLoadedHome(transcripts: snapshot.transcripts, names: snapshot.names, words: words)
        return GlobalSearchChatSource.mergeHomeHits(loaded: hits, daemon: await daemon(query), names: snapshot.names)
    }

    private let windows: AcpmuxChatWindows?
    private let socketPath: String?
    private let localHostName: String?
    private let searchHome: @MainActor (_ query: String) async -> [GlobalSearchChatHit]
    private let open: @MainActor (GlobalSearchChatHit.Target) -> Void

    public init(windows: AcpmuxChatWindows?, socketPath: String?, localHostName: String?,
                searchHome: @escaping @MainActor (_ query: String) async -> [GlobalSearchChatHit],
                open: @escaping @MainActor (GlobalSearchChatHit.Target) -> Void) {
        self.windows = windows
        self.socketPath = socketPath
        self.localHostName = localHostName
        self.searchHome = searchHome
        self.open = open
    }

    public func makeSource() -> GlobalSearchChatSource {
        let windows = windows
        let socketPath = socketPath
        let normalizedLocal = localHostName?.lowercased()
        return GlobalSearchChatSource(
            searchIndexedChats: { query in
                Self.indexedChatStream(query: query, windows: windows)
            },
            searchSessions: { query in
                guard let socketPath else { return [] }
                let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return [] }
                guard let found = try? await AcpmuxSessionPage(socketPath: socketPath).searchAll(
                    query: trimmed, limit: Self.chatLimit, perSession: 1, timeoutMs: Self.sessionTimeoutMs
                ) else { return [] }
                return found.map { hit in
                    let remoteHost = hit.host.flatMap { host -> String? in
                        if let normalizedLocal, host.lowercased() == normalizedLocal { return nil }
                        return host
                    }
                    let reveal = GlobalSearchChatSource.saidReveal(isAnswer: hit.isAnswer, query: trimmed)
                    return GlobalSearchChatHit(
                        id: "globalSearch.session.\(remoteHost ?? "local").\(hit.sessionID)",
                        line: hit.preview,
                        title: hit.title ?? hit.sessionName,
                        harness: hit.harness,
                        host: remoteHost,
                        matches: hit.matches,
                        isAnswer: hit.isAnswer,
                        sessionID: hit.sessionID,
                        agentSessionID: hit.agentSessionID,
                        target: .agentSession(sessionID: hit.sessionID, host: hit.host, reveal: reveal)
                    )
                }
            },
            searchHome: searchHome,
            open: open,
            release: { [weak windows] in
                windows?.close(Self.windowID)
            }
        )
    }

    private static func indexedChatStream(query: String, windows: AcpmuxChatWindows?) -> AsyncStream<[GlobalSearchChatHit]> {
        let (stream, continuation) = AsyncStream.makeStream(of: [GlobalSearchChatHit].self, bufferingPolicy: .bufferingNewest(1))
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let windows, !trimmed.isEmpty else {
            continuation.yield([])
            continuation.finish()
            return stream
        }
        let spec = AcpmuxChatWindows.Spec(window: Self.windowID, limit: Self.chatLimit, topLevel: false,
                                          query: trimmed, count: false, content: true)
        final class Token: Sendable {}
        let token = Token()
        let deliver = { (rows: [AcpmuxChat]) in
            let hits = rows.map { chat in
                let reveal = chat.said.flatMap { GlobalSearchChatSource.saidReveal(isAnswer: $0.isAnswer, query: trimmed) }
                return GlobalSearchChatHit(
                    id: "globalSearch.chat.\(chat.id)",
                    line: chat.said?.snippet,
                    title: chat.displayName ?? chat.title ?? chat.cwd.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? chat.sessionID,
                    harness: chat.harness,
                    host: nil,
                    matches: chat.said?.matches ?? 1,
                    isAnswer: chat.said?.isAnswer ?? true,
                    sessionID: nil,
                    agentSessionID: chat.sessionID,
                    target: .agentChat(key: chat.id, reveal: reveal)
                )
            }
            continuation.yield(hits)
            if !windows.window(Self.windowID).filling { continuation.finish() }
        }
        windows.window(Self.windowID).follow(token) { rows in
            if windows.isAnswered(spec) { deliver(rows) }
        }
        windows.window(Self.windowID).followRefusal(token) {
            continuation.yield([])
            continuation.finish()
        }
        windows.open(spec)
        if windows.isAnswered(spec) {
            deliver(windows.window(Self.windowID).rows)
        } else if !windows.isConnected || windows.isRefused(Self.windowID) {
            continuation.yield([])
            continuation.finish()
        }
        continuation.onTermination = { _ in withExtendedLifetime(token) {} }
        return stream
    }
}
