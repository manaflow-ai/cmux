import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextPalette
import Foundation
import Testing
@testable import CmuxNextApp

/// Search All Windows (⌥⌘F) covers what classic cmux's global search did, scope by scope:
/// tab titles, workspace names and addresses, terminal scrollback, agent transcripts, browser
/// page text, markdown and code file tabs, agent chats (`GlobalSearchChatsTests`), one relevance
/// order over all of them, and an empty query that lists the open tabs, the active workspace's first.
@MainActor
struct GlobalSearchScopesTests {
    /// A tab to put in a fixture workspace.
    private struct Spec {
        let kind: TabKind
        let title: String
        var url = ""
    }

    /// One workspace per name, each with the given tabs, searchable as the handler builds them.
    private static func searchable(_ workspaces: [(name: String, tabs: [Spec])], first: String? = nil,
                                   texts: @escaping (TabModel) -> [GlobalSearchCorpus.TextSource] = { _ in [] })
        throws -> (tabs: [GlobalSearchPage.Tab], byTab: [String: GlobalSearchPage.Tab]) {
        let daemon = DaemonService()
        var surface: UInt64 = 1
        var snapshots: [WorkspaceSnapshot] = []
        for (index, workspace) in workspaces.enumerated() {
            let id = UInt64(index + 1)
            var tabs: [TabSnapshot] = []
            for spec in workspace.tabs {
                tabs.append(TabSnapshot(surface: SurfaceID(rawValue: surface), kind: spec.kind, title: spec.title, url: spec.url))
                surface += 1
            }
            let pane = PaneSnapshot(id: PaneID(rawValue: id), tabs: tabs)
            snapshots.append(WorkspaceSnapshot(id: WorkspaceHandle(rawValue: id), key: nil, name: workspace.name,
                                               screens: [ScreenSnapshot(id: 1, layout: .leaf(PaneID(rawValue: id)), panes: [pane])]))
        }
        daemon.store.apply(snapshot: DaemonTree(workspaces: snapshots))
        let models = daemon.store.workspaces.map { ($0, daemon) }
        let firstID = first.flatMap { name in daemon.store.workspaces.first { $0.displayName == name }?.id }
        let tabs = GlobalSearchHandlers.searchable(GlobalSearchCorpus.ordered(models, first: firstID) { $0.0.id },
                                                   titles: TabTitleResolver(), texts: texts)
        return (tabs, Dictionary(tabs.map { ($0.source.tabID, $0) }, uniquingKeysWith: { first, _ in first }))
    }

    /// The answer for `query` once every read has landed (the stream ends).
    private static func finalAnswer(_ query: String, _ reader: GlobalSearchReader, byTab: [String: GlobalSearchPage.Tab],
                                    openOrder: [String] = [],
                                    reveal: @escaping GlobalSearchPage.Reveal = { _, _ in }) async -> [PaletteItem] {
        var last: [PaletteItem] = []
        for await rows in GlobalSearchPage.answers(query, corpus: reader, byTab: byTab, reveal: reveal, openOrder: openOrder) {
            last = rows
        }
        return last
    }

    private static func run(_ item: PaletteItem?) {
        guard case .perform(let run)? = item?.primary.effect else { return Issue.record("expected a row that runs") }
        run()
    }

    private static func lines(_ texts: [String]) -> @Sendable () async -> [String]? { { texts } }

    // MARK: Scopes

    @Test func browserPageTextIsSearchedAndShowFindsTheMatchInThePage() async throws {
        let page = Spec(kind: .browser, title: "Pricing", url: "https://example.com/pricing")
        let (tabs, byTab) = try Self.searchable([("Research", [page])]) { tab in
            tab.kind == .browser ? [GlobalSearchCorpus.TextSource(origin: .page, read: Self.lines(["Plans", "Enterprise includes SSO and audit logs"]))] : []
        }
        let reader = GlobalSearchReader(tabs.map(\.source))
        defer { reader.release() }
        var needle: String?
        let rows = await Self.finalAnswer("sso", reader, byTab: byTab) { _, found in needle = found }
        let row = try #require(rows.first)
        #expect(rows.count == 1)
        #expect(row.title == "Enterprise includes SSO and audit logs")
        #expect(row.subtitle?.hasPrefix("Research") == true)
        #expect(row.subtitle?.hasSuffix(" · " + GlobalSearchStrings.labels.pageText) == true)
        #expect(row.symbol == "globe")
        Self.run(row)
        #expect(needle == "SSO")
    }

    @Test func fileTabTextIsSearchedAndShowFindsTheMatchInTheFile() async throws {
        let source = GlobalSearchCorpus.Source(tabID: "notes", title: "PLAN.md Docs", terminal: nil, agent: nil)
        var file = source
        file.texts = [GlobalSearchCorpus.TextSource(origin: .file, read: Self.lines(["# Plan", "Ship the zqx rollout Friday"]))]
        let corpus = await GlobalSearchCorpus.load([file])
        let found = await corpus.hits(["zqx"])
        let hit = try #require(found.hits.first)
        #expect(hit.origin == .file)
        #expect(hit.line == "Ship the zqx rollout Friday")
        #expect(GlobalSearchCorpus.Origin.file.findable)
    }

    @Test func terminalScrollbackIsSearchedAndShowRunsFindOnTheLine() async throws {
        let shell = Spec(kind: .pty, title: "zsh")
        let (tabs, byTab) = try Self.searchable([("Server", [shell])])
        let (reads, feed) = AsyncStream.makeStream(of: GlobalSearchCorpus.Read.self, bufferingPolicy: .bufferingOldest(1))
        let reader = GlobalSearchReader(tabs.map(\.source), reads: reads)
        defer { reader.release() }
        feed.yield(GlobalSearchCorpus.Read(index: 0, texts: [GlobalSearchCorpus.Content(
            origin: .terminal, lines: ["$ make", "error: Linker failed with exit code 1"])], unreadable: false))
        feed.finish()
        var needle: String?
        let rows = await Self.finalAnswer("linker", reader, byTab: byTab) { _, found in needle = found }
        let row = try #require(rows.first)
        #expect(row.title == "error: Linker failed with exit code 1")
        #expect(row.symbol == "terminal")
        Self.run(row)
        #expect(needle == "Linker")
    }

    @Test func agentTranscriptIsSearchedAndNamedByItsAgent() async throws {
        let shell = Spec(kind: .pty, title: "claude")
        let (tabs, byTab) = try Self.searchable([("Agents", [shell])])
        let (reads, feed) = AsyncStream.makeStream(of: GlobalSearchCorpus.Read.self, bufferingPolicy: .bufferingOldest(1))
        let reader = GlobalSearchReader(tabs.map(\.source), reads: reads)
        defer { reader.release() }
        feed.yield(GlobalSearchCorpus.Read(index: 0, texts: [GlobalSearchCorpus.Content(
            origin: .transcript("claude"), lines: ["I moved the zqx cache into Rust"])], unreadable: false))
        feed.finish()
        var needle: String? = "unset"
        let rows = await Self.finalAnswer("zqx", reader, byTab: byTab) { _, found in needle = found }
        let row = try #require(rows.first)
        #expect(row.subtitle?.contains("Claude") == true)
        Self.run(row)
        // A transcript line is not what the terminal shows: no Find, the tab is shown.
        #expect(needle == nil)
    }

    @Test func titlesWorkspaceNamesAndAddressesAreSearched() async throws {
        let page = Spec(kind: .browser, title: "Guide", url: "https://docs.zqx.dev/guide")
        let shell = Spec(kind: .pty, title: "zsh")
        let (tabs, _) = try Self.searchable([("Docs", [page]), ("Billing", [shell])])
        let corpus = GlobalSearchCorpus(titles: tabs.map(\.source))
        #expect(await corpus.hits(["zqx.dev"]).hits.map(\.tabID) == [tabs[0].source.tabID])
        #expect(await corpus.hits(["billing"]).hits.map(\.tabID) == [tabs[1].source.tabID])
        #expect(await corpus.hits(["guide"]).hits.first?.titleMatched == true)
    }

    // MARK: Reads

    @Test func aPageOrFileThatNeverAnswersIsLeftOutAfterItsTimeout() async {
        let hung: @Sendable () async -> [String]? = {
            try? await Task.sleep(for: .seconds(30))
            return ["late"]
        }
        let lines = await GlobalSearchCorpus.reading(hung, timeout: .milliseconds(20))
        #expect(lines == nil)
        #expect(await GlobalSearchCorpus.reading(Self.lines(["fast"]), timeout: .seconds(5)) == ["fast"])
    }

    @Test func longTextsKeepTheirFirstLinesOnly() {
        let text = (0..<(GlobalSearchCorpus.maxTextLines + 50)).map(String.init).joined(separator: "\n")
        let lines = GlobalSearchCorpus.lines(text)
        #expect(lines.count == GlobalSearchCorpus.maxTextLines)
        #expect(lines.first == "0")
    }

    // MARK: Ranking

    @Test func titleThenWholeWordsThenPhraseRankAboveSubstrings() async {
        var corpus = GlobalSearchCorpus(titles: [
            GlobalSearchCorpus.Source(tabID: "inside", title: "zsh", terminal: nil, agent: nil),
            GlobalSearchCorpus.Source(tabID: "word", title: "zsh", terminal: nil, agent: nil),
            GlobalSearchCorpus.Source(tabID: "phrase", title: "zsh", terminal: nil, agent: nil),
            GlobalSearchCorpus.Source(tabID: "title", title: "Deploy notes", terminal: nil, agent: nil),
        ])
        corpus.apply(.init(index: 0, texts: [.init(origin: .terminal, lines: ["predeploy staging hooks"])], unreadable: false))
        corpus.apply(.init(index: 1, texts: [.init(origin: .terminal, lines: ["staging: deploy queued"])], unreadable: false))
        corpus.apply(.init(index: 2, texts: [.init(origin: .terminal, lines: ["deploy staging now"])], unreadable: false))
        #expect(await corpus.hits(["deploy"]).hits.map(\.tabID) == ["title", "word", "phrase", "inside"])
        // Two words: the typed phrase beats the same words apart, which beat a word inside another.
        let two = await corpus.hits(["deploy", "staging"]).hits.map(\.tabID)
        #expect(two == ["phrase", "word", "inside"])
    }

    @Test func chatAndTabRowsShareOneOrder() throws {
        let weak = GlobalSearchCorpus.Hit(tabID: "t", line: "predeployment", origin: .terminal, count: 1, titleMatched: false,
                                          score: GlobalSearchCorpus.score(line: "predeployment", title: "zsh", words: ["deploy"],
                                                                          count: 1, titleMatched: false))
        let shell = GlobalSearchChatSource.OpenTab(tabID: "t", title: "zsh", place: "Ops › zsh", acpmuxSessionID: nil,
                                                   harnessSessionID: nil, symbol: "terminal", reveal: { _ in }, revealChat: { _ in })
        let chat = GlobalSearchChatHit(id: "globalSearch.session.local.s1", line: "Deploy finished on staging", title: "Release",
                                       harness: "codex", host: nil, matches: 1, isAnswer: true, sessionID: "s1",
                                       agentSessionID: nil, target: .agentSession(sessionID: "s1", host: nil, reveal: nil))
        let rows = GlobalSearchChatSource.items([weak], limited: false, unreadable: 0, chatHits: [chat], words: ["deploy"],
                                                byTab: ["t": shell], labels: GlobalSearchStrings.labels,
                                                openChat: { _ in }, done: {})
        #expect(rows.map(\.id) == ["globalSearch.session.local.s1", "globalSearch.tab.t"])
    }

    // MARK: Empty query

    @Test func anEmptyQueryListsTheOpenTabsActiveWorkspaceFirst() async throws {
        let a = Spec(kind: .pty, title: "build")
        let b = Spec(kind: .browser, title: "Dashboard", url: "https://example.com")
        let (tabs, byTab) = try Self.searchable([("Alpha", [a]), ("Beta", [b])], first: "Beta")
        #expect(tabs.map(\.located.workspace.displayName) == ["Beta", "Alpha"])
        let reader = GlobalSearchReader(tabs.map(\.source), reads: AsyncStream { $0.finish() })
        defer { reader.release() }
        var shown: String?
        let rows = await Self.finalAnswer("", reader, byTab: byTab, openOrder: tabs.map(\.source.tabID)) { located, _ in
            shown = located.tab.id
        }
        #expect(rows.map(\.id) == tabs.map { "globalSearch.tab.\($0.source.tabID)" })
        #expect(rows.first?.symbol == "globe")
        Self.run(rows.first)
        #expect(shown == tabs[0].source.tabID)
    }
}
