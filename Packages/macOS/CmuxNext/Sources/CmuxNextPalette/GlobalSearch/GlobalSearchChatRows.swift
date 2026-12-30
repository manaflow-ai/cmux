import AppKit
import CmuxAgentBrands
import CmuxNextActions
import Foundation

/// The page's text: every title at once, each terminal's and transcript's text as its read ends.
package typealias GlobalSearchReader = PaletteLiveRead<GlobalSearchCorpus>

extension PaletteLiveRead where Value == GlobalSearchCorpus {
    /// Reads `sources` (or the given `reads`, tests) as the page opens.
    package convenience init(_ sources: [GlobalSearchCorpus.Source], reads: AsyncStream<GlobalSearchCorpus.Read>? = nil) {
        self.init(GlobalSearchCorpus(titles: sources), empty: GlobalSearchCorpus(), updates: reads ?? GlobalSearchCorpus.reads(sources)) {
            $0.apply($1)
        }
    }
}

extension GlobalSearchChatSource {
    @MainActor
    private final class MergeState {
        var corpusHits: [GlobalSearchCorpus.Hit] = []
        var corpusLimited = false
        var unreadable = 0
        var corpusComplete = false
        var indexedChats: [GlobalSearchChatHit] = []
        var indexedComplete = false
        var sessionHits: [GlobalSearchChatHit] = []
        var sessionsComplete = false
        var homeHits: [GlobalSearchChatHit] = []
        var homeComplete = false
        var finished = false

        var isReading: Bool {
            !(corpusComplete && indexedComplete && sessionsComplete && homeComplete)
        }
    }

    /// Builds a `PalettePageSpec` for Search All Windows backed by `sources` and this live chat source.
    package func page(id: String, title: String, placeholder: String, query: String,
                      sources: [GlobalSearchCorpus.Source], byTab: [String: OpenTab],
                      labels: Labels) -> PalettePageSpec {
        let corpus = GlobalSearchReader(sources)
        let releaseChats = release
        let source = self
        return PalettePageSpec(
            id: id, title: title, placeholder: placeholder, symbol: "magnifyingglass",
            providers: [], initialQuery: query,
            onCancel: {
                corpus.release()
                releaseChats()
            },
            queryResults: { query in
                source.answers(query, corpus: corpus, byTab: byTab, labels: labels)
            },
            filtersByQuery: false
        )
    }

    /// Streams merged palette items from `corpus` and this live chat source as each backend answers.
    package func answers(_ query: String, corpus: GlobalSearchReader,
                         byTab: [String: OpenTab], labels: Labels) -> AsyncStream<[PaletteItem]> {
        let words = GlobalSearchCorpus.words(query)
        let (stream, continuation) = AsyncStream.makeStream(of: [PaletteItem].self, bufferingPolicy: .bufferingNewest(1))
        guard !words.isEmpty else {
            continuation.yield([Self.notice(labels.prompt, id: "prompt")])
            continuation.finish()
            return stream
        }
        let state = MergeState()
        let openChat = open
        let releaseChats = release
        let done: @MainActor () -> Void = {
            corpus.release()
            releaseChats()
        }
        let emit: @MainActor () -> Void = {
            guard !state.finished else { return }
            let reading = state.isReading
            let mergedChats = Self.merge(sessions: state.sessionHits, indexed: state.indexedChats, home: state.homeHits)
            let hasMatch = !state.corpusHits.isEmpty || !mergedChats.isEmpty
            // Nothing yet while reading: keep the older query's rows until a hit lands or all reads end.
            if !hasMatch, reading { return }
            let rows = Self.items(state.corpusHits, limited: state.corpusLimited, unreadable: state.unreadable,
                                  chatHits: mergedChats, words: words, byTab: byTab, labels: labels,
                                  reading: reading, openChat: openChat, done: done)
            continuation.yield(rows)
            if !reading {
                state.finished = true
                continuation.finish()
            }
        }
        // task-owner: the palette's search of this query; ending the stream cancels all four tasks.
        let corpusTask = Task {
            for await snapshot in corpus.states() {
                let found = await snapshot.value.hits(words)
                guard !Task.isCancelled else { return }
                state.corpusHits = found.hits
                state.corpusLimited = found.limited
                state.unreadable = snapshot.value.unreadable
                state.corpusComplete = snapshot.complete
                emit()
            }
            guard !Task.isCancelled else { return }
            state.corpusComplete = true
            emit()
        }
        let indexedStream = searchIndexedChats(query)
        let indexedTask = Task {
            for await hits in indexedStream {
                guard !Task.isCancelled else { return }
                state.indexedChats = hits
                emit()
            }
            guard !Task.isCancelled else { return }
            state.indexedComplete = true
            emit()
        }
        let sessionSearch = searchSessions
        let sessionsTask = Task {
            let hits = await sessionSearch(query)
            guard !Task.isCancelled else { return }
            state.sessionHits = hits
            state.sessionsComplete = true
            emit()
        }
        let homeSearch = searchHome
        let homeTask = Task {
            let hits = await homeSearch(query)
            guard !Task.isCancelled else { return }
            state.homeHits = hits
            state.homeComplete = true
            emit()
        }
        continuation.onTermination = { _ in
            corpusTask.cancel()
            indexedTask.cancel()
            sessionsTask.cancel()
            homeTask.cancel()
        }
        return stream
    }

    /// Builds merged, deduplicated palette rows from corpus hits and chat hits.
    package static func items(_ hits: [GlobalSearchCorpus.Hit], limited: Bool, unreadable: Int,
                              chatHits: [GlobalSearchChatHit], words: [String], byTab: [String: OpenTab],
                              labels: Labels, reading: Bool = false,
                              openChat: @escaping @MainActor (GlobalSearchChatHit.Target) -> Void,
                              done: @escaping @MainActor () -> Void) -> [PaletteItem] {
        var tabBySession: [String: OpenTab] = [:]
        var tabByHarnessID: [String: OpenTab] = [:]
        for tab in byTab.values {
            if let sid = tab.acpmuxSessionID, !sid.isEmpty, tabBySession[sid] == nil { tabBySession[sid] = tab }
            if let hid = tab.harnessSessionID, !hid.isEmpty, tabByHarnessID[hid] == nil { tabByHarnessID[hid] = tab }
        }
        func matchingTab(for hit: GlobalSearchChatHit) -> OpenTab? {
            if let sid = hit.sessionID, let tab = tabBySession[sid] { return tab }
            if let hid = hit.agentSessionID, let tab = tabByHarnessID[hid] { return tab }
            return nil
        }

        var chatHitForTab: [String: GlobalSearchChatHit] = [:]
        for hit in chatHits where hit.line != nil {
            if let tab = matchingTab(for: hit), chatHitForTab[tab.tabID] == nil { chatHitForTab[tab.tabID] = hit }
        }

        var rows: [PaletteItem] = []
        var seenTabs = Set<String>()
        var seenChatIDs = Set<String>()
        var seenSessions = Set<String>()
        var seenHarnessIDs = Set<String>()

        func markSeen(tab: OpenTab?, chat: GlobalSearchChatHit?) {
            if let tab {
                seenTabs.insert(tab.tabID)
                if let sid = tab.acpmuxSessionID, !sid.isEmpty { seenSessions.insert(sid) }
                if let hid = tab.harnessSessionID, !hid.isEmpty { seenHarnessIDs.insert(hid) }
            }
            if let chat {
                seenChatIDs.insert(chat.id)
                if let sid = chat.sessionID, !sid.isEmpty { seenSessions.insert(sid) }
                if let hid = chat.agentSessionID, !hid.isEmpty { seenHarnessIDs.insert(hid) }
            }
        }

        for hit in hits {
            guard let tab = byTab[hit.tabID] else { continue }
            if hit.line == nil, let chatHit = chatHitForTab[tab.tabID] {
                rows.append(openChatTabItem(chatHit, words: words, in: tab, labels: labels, done: done))
                markSeen(tab: tab, chat: chatHit)
            } else {
                rows.append(tabItem(hit, words: words, in: tab, labels: labels, done: done))
                markSeen(tab: tab, chat: nil)
            }
        }
        for chatHit in chatHits {
            guard let tab = matchingTab(for: chatHit), !seenTabs.contains(tab.tabID) else { continue }
            rows.append(openChatTabItem(chatHit, words: words, in: tab, labels: labels, done: done))
            markSeen(tab: tab, chat: chatHit)
        }
        for chatHit in chatHits {
            if seenChatIDs.contains(chatHit.id) { continue }
            if let sid = chatHit.sessionID, seenSessions.contains(sid) { continue }
            if let hid = chatHit.agentSessionID, seenHarnessIDs.contains(hid) { continue }
            rows.append(chatItem(chatHit, words: words, labels: labels, openChat: openChat, done: done))
            markSeen(tab: nil, chat: chatHit)
        }

        let overflowed = limited || rows.count > GlobalSearchCorpus.limit
        if rows.count > GlobalSearchCorpus.limit { rows = Array(rows.prefix(GlobalSearchCorpus.limit)) }
        if rows.isEmpty, !reading { rows.append(notice(labels.noMatches, id: "none")) }
        if overflowed { rows.append(notice(labels.limited(GlobalSearchCorpus.limit), id: "limited")) }
        if unreadable > 0, !reading { rows.append(notice(labels.unreadable(unreadable), id: "unreadable")) }
        return rows
    }

    private static func tabItem(_ hit: GlobalSearchCorpus.Hit, words: [String], in tab: OpenTab, labels: Labels,
                                done: @escaping @MainActor () -> Void) -> PaletteItem {
        let line = hit.line
        let needle = hit.origin == .terminal ? line.map { GlobalSearchCorpus.needle(in: $0, words: words) } : nil
        var subtitle = tab.place
        if case .transcript(let harness) = hit.origin { subtitle += " · " + agentName(harness) }
        let symbol: String = if case .transcript = hit.origin { "bubble.left.and.text.bubble.right" } else { tab.symbol }
        var item = PaletteItem(
            id: "globalSearch.tab.\(hit.tabID)",
            title: line.map { GlobalSearchCorpus.snippet($0, words: words) } ?? tab.title,
            subtitle: subtitle,
            accessory: hit.count > 1 ? labels.matches(hit.count) : nil,
            symbol: symbol,
            primary: PaletteCommand(id: "show", title: labels.show, symbol: "return", effect: .perform {
                done()
                tab.reveal(needle)
            }),
            secondary: line.map { [copyLineCommand($0, title: labels.copyLine, done: done)] } ?? [])
        item.hoverTarget = ActionTargetRef(kind: .tab, id: hit.tabID)
        return item
    }

    private static func openChatTabItem(_ hit: GlobalSearchChatHit, words: [String], in tab: OpenTab, labels: Labels,
                                        done: @escaping @MainActor () -> Void) -> PaletteItem {
        var subtitle = tab.place
        if let harness = hit.harness, !harness.isEmpty { subtitle += " · " + agentName(harness) }
        var item = PaletteItem(
            id: "globalSearch.tab.\(tab.tabID)",
            title: hit.line.map { GlobalSearchCorpus.snippet($0, words: words) } ?? tab.title,
            subtitle: subtitle,
            accessory: hit.matches > 1 ? labels.matches(hit.matches) : nil,
            symbol: "bubble.left.and.text.bubble.right",
            brand: hit.harness.flatMap { AgentBrandCatalog.brand(for: $0)?.rawValue },
            primary: PaletteCommand(id: "show", title: labels.show, symbol: "return", effect: .perform {
                done()
                tab.revealChat(hit.revealTurn)
            }),
            secondary: hit.line.map { [copyLineCommand($0, title: labels.copyLine, done: done)] } ?? [])
        item.hoverTarget = ActionTargetRef(kind: .tab, id: tab.tabID)
        return item
    }

    private static func chatItem(_ hit: GlobalSearchChatHit, words: [String], labels: Labels,
                                 openChat: @escaping @MainActor (GlobalSearchChatHit.Target) -> Void,
                                 done: @escaping @MainActor () -> Void) -> PaletteItem {
        var subtitleParts = [hit.title]
        if let harness = hit.harness, !harness.isEmpty { subtitleParts.append(agentName(harness)) }
        if let host = hit.host, !host.isEmpty { subtitleParts.append(host) }
        return PaletteItem(
            id: hit.id,
            title: hit.line.map { GlobalSearchCorpus.snippet($0, words: words) } ?? hit.title,
            subtitle: subtitleParts.joined(separator: " · "),
            accessory: hit.matches > 1 ? labels.matches(hit.matches) : nil,
            symbol: hit.harness == nil ? "bubble.left" : "bubble.left.and.text.bubble.right",
            brand: hit.harness.flatMap { AgentBrandCatalog.brand(for: $0)?.rawValue },
            primary: PaletteCommand(id: "show", title: labels.show, symbol: "return", effect: .perform {
                done()
                openChat(hit.target)
            }),
            secondary: hit.line.map { [copyLineCommand($0, title: labels.copyLine, done: done)] } ?? [])
    }

    private static func copyLineCommand(_ line: String, title: String, done: @escaping @MainActor () -> Void) -> PaletteCommand {
        PaletteCommand(id: "copyLine", title: title, symbol: "doc.on.doc", effect: .perform {
            done()
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(line, forType: .string)
        })
    }

    public static func notice(_ text: String, id: String) -> PaletteItem {
        PaletteItem(id: "globalSearch.notice.\(id)", title: text, symbol: "info.circle", isEnabled: false, primary:
            PaletteCommand(id: "none", title: text, effect: .performKeepingOpen {}))
    }
}
