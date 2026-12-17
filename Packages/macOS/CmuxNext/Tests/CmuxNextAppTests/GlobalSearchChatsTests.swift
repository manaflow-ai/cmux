import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextPalette
import Foundation
import Testing
@testable import CmuxNextApp

/// Regression tests for https://github.com/manaflow-ai/cmux/issues/77224:
/// Search All Windows (⌥⌘F) finds agent chat messages (open conversation tabs,
/// closed/background/peer acpmux sessions, indexed local chats) and Home/Chief
/// messages — e.g. dev build links posted by chats — without duplicating open tabs.
@MainActor
struct GlobalSearchChatsTests {
    private static let host = "install:this-mac"

    private static func makeAgentChatTab(sessionID: String, harness: String, workspaceName: String,
                                         tabTitle: String = "Fix search") throws -> (GlobalSearchPage.Tab, [String: GlobalSearchPage.Tab]) {
        let daemon = DaemonService()
        var chat = TabSnapshot(surface: 1, kind: .conversation, title: tabTitle, url: "about:blank")
        chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: Self.host, session: sessionID, harness: harness))
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [chat])])
        daemon.store.apply(snapshot: DaemonTree(workspaces: [
            WorkspaceSnapshot(id: 1, key: nil, name: workspaceName, screens: [screen]),
        ]))
        let workspace = try #require(daemon.store.workspaces.first)
        let tabs = AgentTabStore(build: nil, registry: ActionRegistry.standard(), environment: [:], showcase: true)
        tabs.localHost = Self.host
        let searched = GlobalSearchHandlers.searchable([(workspace, daemon)], titles: TabTitleResolver(agentTabs: tabs), agentTabs: tabs)
        let tab = try #require(searched.first)
        return (tab, [tab.source.tabID: tab])
    }

    @Test func openAgentChatTabMatchesMessageContentAndRevealsSaidTurn() async throws {
        let (tab, byTab) = try Self.makeAgentChatTab(sessionID: "s-devbuild", harness: "antigravity", workspaceName: "Release")
        #expect(tab.acpmuxSessionID == "s-devbuild")

        let (reads, feed) = AsyncStream.makeStream(of: GlobalSearchCorpus.Read.self, bufferingPolicy: .bufferingOldest(1))
        feed.finish()
        let reader = GlobalSearchReader([tab.source], reads: reads)
        defer { reader.release() }

        let hit = GlobalSearchChatHit(
            id: "globalSearch.session.local.s-devbuild",
            line: "Dev build ready: cmux-dev-77224.dmg",
            title: "Ship search fix",
            harness: "antigravity",
            host: nil,
            matches: 3,
            isAnswer: true,
            sessionID: "s-devbuild",
            agentSessionID: nil,
            target: .agentSession(sessionID: "s-devbuild", host: nil, reveal: "said:answer:cmux-dev-77224")
        )
        let chatSource = GlobalSearchChatSource(
            searchIndexedChats: { _ in AsyncStream { $0.finish() } },
            searchSessions: { _ in [hit] },
            searchHome: { _ in [] },
            open: { _ in },
            release: {}
        )

        var revealedTabID: String?
        var revealedTurn: String?
        var finalRows: [PaletteItem] = []
        for await rows in GlobalSearchPage.answers(
            "cmux-dev-77224", corpus: reader, byTab: byTab, chats: chatSource,
            reveal: { _, _ in },
            revealChat: { located, turn in
                revealedTabID = located.tab.id
                revealedTurn = turn
            }
        ) {
            finalRows = rows
        }

        let row = try #require(finalRows.first)
        #expect(finalRows.count == 1)
        #expect(row.id == "globalSearch.tab.\(tab.source.tabID)")
        #expect(row.title.contains("cmux-dev-77224"))
        #expect(row.subtitle?.contains("Release") == true)
        #expect(row.subtitle?.contains("Antigravity") == true)
        #expect(row.accessory == GlobalSearchStrings.matches(3))
        #expect(row.secondary.contains { $0.id == "copyLine" })

        if case .perform(let run) = row.primary.effect {
            run()
        } else {
            Issue.record("expected primary effect to reveal the open agent chat tab")
        }
        #expect(revealedTabID == tab.source.tabID)
        #expect(revealedTurn == "said:answer:cmux-dev-77224")
    }

    @Test func titleMatchedOpenAgentChatUpgradesWithSnippetWithoutDuplicating() async throws {
        let (tab, byTab) = try Self.makeAgentChatTab(sessionID: "s-upgrade", harness: "claude", workspaceName: "DevBuild")
        let titleHit = GlobalSearchCorpus.Hit(tabID: tab.source.tabID, line: nil, origin: nil, count: 0, titleMatched: true)
        let chatHit = GlobalSearchChatHit(
            id: "globalSearch.session.local.s-upgrade",
            line: "Built DevBuild artifact #77224",
            title: "DevBuild",
            harness: "claude",
            host: nil,
            matches: 2,
            isAnswer: true,
            sessionID: "s-upgrade",
            agentSessionID: "ext-upgrade",
            target: .agentSession(sessionID: "s-upgrade", host: nil, reveal: "said:answer:devbuild")
        )
        let duplicateIndexedHit = GlobalSearchChatHit(
            id: "globalSearch.chat.claude-code:ext-upgrade",
            line: "Built DevBuild artifact #77224",
            title: "DevBuild",
            harness: "claude-code",
            host: nil,
            matches: 2,
            isAnswer: true,
            sessionID: nil,
            agentSessionID: "ext-upgrade",
            target: .agentChat(key: "claude-code:ext-upgrade", reveal: "said:answer:devbuild")
        )

        let merged = GlobalSearchChatSource.merge(sessions: [chatHit], indexed: [duplicateIndexedHit], home: [])
        #expect(merged.count == 1)

        let rows = GlobalSearchPage.items(
            [titleHit], limited: false, unreadable: 0, chatHits: merged, words: ["devbuild"],
            byTab: byTab, reveal: { _, _ in }, done: {}
        )
        #expect(rows.count == 1)
        let row = try #require(rows.first)
        #expect(row.id == "globalSearch.tab.\(tab.source.tabID)")
        #expect(row.title.contains("Built DevBuild artifact"))
        #expect(row.accessory == GlobalSearchStrings.matches(2))
    }

    @Test func closedAndRemoteChatsAndHomeConversationsOpenTheirTargets() throws {
        let remoteHit = GlobalSearchChatHit(
            id: "globalSearch.session.cloud-vm.s-remote",
            line: "Uploaded cmux-dev-remote.dmg",
            title: "Nightly Builder",
            harness: "codex",
            host: "cloud-vm",
            matches: 1,
            isAnswer: true,
            sessionID: "s-remote",
            agentSessionID: nil,
            target: .agentSession(sessionID: "s-remote", host: "cloud-vm", reveal: "said:answer:cmux-dev-remote")
        )
        let homeHit = GlobalSearchChatHit(
            id: "globalSearch.home.chief-1",
            line: "Here is the dev build link: cmux-dev-remote",
            title: "Chief",
            harness: nil,
            host: nil,
            matches: 1,
            isAnswer: true,
            sessionID: nil,
            agentSessionID: nil,
            target: .homeConversation(id: "chief-1")
        )

        var opened: [GlobalSearchChatHit.Target] = []
        let rows = GlobalSearchPage.items(
            [], limited: false, unreadable: 0, chatHits: [remoteHit, homeHit], words: ["cmux-dev-remote"],
            byTab: [:], reveal: { _, _ in }, openChat: { opened.append($0) }, done: {}
        )
        #expect(rows.count == 2)
        #expect(rows[0].subtitle == "Nightly Builder · Codex · cloud-vm")
        #expect(rows[1].subtitle == "Chief")

        for row in rows {
            if case .perform(let run) = row.primary.effect { run() }
        }
        #expect(opened == [remoteHit.target, homeHit.target])
    }

    @Test func searchLoadedHomeFindsNewestMatchingLineAcrossTranscripts() {
        let older = GlobalSearchChatHit.HomeMessage(
            text: "First dev build cmux-dev-100", createdAt: Date(timeIntervalSince1970: 100)
        )
        let newer = GlobalSearchChatHit.HomeMessage(
            text: "Updated dev build cmux-dev-100 ready", createdAt: Date(timeIntervalSince1970: 200)
        )

        let hits = GlobalSearchChatSource.searchLoadedHome(
            transcripts: ["chief-cloud": [older, newer]],
            names: ["chief-cloud": "Cloud Chief"],
            words: ["dev", "cmux-dev-100"]
        )
        #expect(hits.count == 1)
        #expect(hits[0].title == "Cloud Chief")
        #expect(hits[0].line == "Updated dev build cmux-dev-100 ready")
        #expect(hits[0].matches == 2)
        #expect(hits[0].target == .homeConversation(id: "chief-cloud"))
    }

    @Test func acpmuxSessionSearchParserDeduplicatesLegacyHitsAndReadsMetadata() {
        let payload: [String: Any] = [
            "hits": [
                [
                    "session": "builder",
                    "sessionId": "s1",
                    "title": "Dev Build Runner",
                    "harness": "antigravity",
                    "agentSessionId": "ext-1",
                    "host": "cloud-1",
                    "at": NSNumber(value: 2000),
                    "seq": NSNumber(value: 20),
                    "role": "assistant",
                    "preview": "Built cmux-dev-77224",
                ],
                [
                    "session": "builder",
                    "sessionId": "s1",
                    "host": "cloud-1",
                    "at": NSNumber(value: 1000),
                    "seq": NSNumber(value: 10),
                    "role": "user",
                    "preview": "Please make cmux-dev-77224",
                ],
            ],
        ]
        let hits = AcpmuxSessionPage.searchHits(in: payload)
        #expect(hits.count == 1)
        #expect(hits[0].sessionID == "s1")
        #expect(hits[0].title == "Dev Build Runner")
        #expect(hits[0].harness == "antigravity")
        #expect(hits[0].agentSessionID == "ext-1")
        #expect(hits[0].host == "cloud-1")
        #expect(hits[0].isAnswer == true)
        #expect(hits[0].matches == 2)
    }

    @Test func agentNameFormatsMultipleHarnesses() {
        #expect(GlobalSearchStrings.agentName("codex") == "Codex")
        #expect(GlobalSearchStrings.agentName("claude").lowercased().contains("claude"))
        #expect(GlobalSearchStrings.agentName("antigravity").lowercased().contains("antigravity"))
        #expect(GlobalSearchStrings.agentName("custom-agent") == "Custom-agent")
    }
}
