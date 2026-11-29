import Foundation
import Testing
import CmuxHomeCoreTestSupport
@testable import CmuxHomeCore

@MainActor struct HomeAgentHydrationTests {
    @Test func aThreeHundredReportHistoryPageInvalidatesOnceAndRetainsEveryResult() async throws {
        let source = DeferredAgentSnapshotSource()
        let store = HomeStore(source: source)
        store.start()
        defer { store.stop() }
        await waitUntil { store.isOnline && !store.rows.isEmpty }
        let conversation = ConversationID("conv_aziz")
        await store.open(conversation)
        await waitUntil { store.agentMessageReads[conversation] == nil }
        let question = try #require(store.transcript(for: conversation).first?.messageID)
        let questionKey = try #require(store.transcript(for: conversation).first?.key)
        let chief = ParticipantID("agent_mux")
        let reports: [HomeAgentRun] = (0..<300).map { index in
            .init(conversation: conversation, id: "reports:\(index)", author: chief, turn: nil,
                  answers: [question], revision: 1, messages: [
                    .init(id: "report:a\(index):1", sequence: 1, revision: 1,
                          peer: "a\(index)", outgoing: false, text: "Result \(index)",
                          date: Date(timeIntervalSince1970: 100))
                  ])
        }
        await source.prepare(reports, deferred: false)
        let baseline = store.transcriptVersion[conversation, default: 0]
        store.requestAgentMessages(conversation)
        let read = try #require(store.agentMessageReads[conversation])
        await read.value

        #expect(store.transcriptVersion[conversation, default: 0] == baseline + 1)
        // Current Home folds all 300 reports behind the assignment's one disclosure.
        let collapsed = store.transcript(for: conversation).filter(\.isReadOnly)
        #expect(collapsed.count == 1)
        // The fold keeps all identities even when its visible name preview is capped.
        if case let .fold(count, peers, expanded)? = collapsed.first?.agentMessage?.kind {
            #expect(count == 300)
            #expect(Set(peers).count == 300)
            #expect(!expanded)
        } else {
            #expect(false, "Expected the 300-report fold")
        }
        let group = HomeAgentMessageRow.groupID(author: chief, anchor: questionKey)
        store.toggleAgentMessages(group, in: conversation)
        #expect(store.isAgentMessagesExpanded(group, in: conversation))
        #expect(store.transcriptVersion[conversation, default: 0] == baseline + 2)
        let expanded = store.transcript(for: conversation).filter(\.isReadOnly)
        #expect(expanded.count == 301) // one disclosure + all 300 reports
        let results = expanded.filter { $0.plainText.contains("Result ") }
        #expect(results.count == 300)
        #expect(Set(results.map(\.plainText)).count == 300)
        #expect(results.contains { $0.plainText.contains("Result 299") })

        // Replaying the same snapshot must leave the visible transcript unchanged.
        await source.prepare(reports, deferred: false)
        store.requestAgentMessages(conversation)
        let replay = try #require(store.agentMessageReads[conversation])
        await replay.value
        #expect(store.transcriptVersion[conversation, default: 0] == baseline + 2)
    }

    @Test func deferredCloudSnapshotPreservesLiveRefusalAndFillsMissingSteps() async throws {
        let source = DeferredAgentSnapshotSource()
        let store = HomeStore(source: source)
        store.start()
        defer { store.stop() }
        await waitUntil { store.isOnline && !store.rows.isEmpty }
        let conversation = ConversationID("conv_aziz")
        await store.open(conversation)
        await waitUntil { store.agentMessageReads[conversation] == nil }
        let question = try #require(store.transcript(for: conversation).first?.messageID)
        let questionKey = try #require(store.transcript(for: conversation).first?.key)
        let chief = ParticipantID("agent_mux")
        func run(_ text: String, missingStep: Bool = false) -> HomeAgentRun {
            var messages: [HomeAgentRun.Message] = [
                .init(id: "tell", sequence: 1, revision: 0, peer: "a1", outgoing: true,
                      text: text, date: Date(timeIntervalSince1970: 100))
            ]
            if missingStep {
                messages.append(.init(id: "report", sequence: 2, revision: 0, peer: "a1", outgoing: false,
                                      text: "Earlier report", date: Date(timeIntervalSince1970: 101)))
            }
            return .init(conversation: conversation, id: "run", author: chief, turn: nil,
                         answers: [question], revision: 0, messages: messages)
        }
        func live(_ update: HomeAgentRun) {
            store.handle(.live(.run(.init(conversation: conversation, author: chief, run: update.id,
                                         turn: nil, status: "running", agentRun: update))))
        }

        live(run("Pending tell"))
        await source.prepare([run("Pending tell", missingStep: true)], deferred: true)
        store.requestAgentMessages(conversation)
        let hydration = try #require(store.agentMessageReads[conversation])
        await source.waitForRead()
        live(run("Tell refused: agent cancelled"))
        await source.release()
        await hydration.value

        // The tell and the report fold into one row; open it to read both (a click on that row).
        let group = HomeAgentMessageRow.groupID(author: chief, anchor: questionKey)
        #expect(store.transcript(for: conversation).filter(\.isReadOnly).count == 1)
        store.toggleAgentMessages(group, in: conversation)
        #expect(store.isAgentMessagesExpanded(group, in: conversation))
        let hydrated = store.transcript(for: conversation).filter(\.isReadOnly)
        #expect(hydrated.count == 3)
        #expect(hydrated.contains { $0.plainText.hasSuffix("Tell refused: agent cancelled") })
        #expect(hydrated.contains { $0.plainText.hasSuffix("Earlier report") })
        #expect(!hydrated.contains { $0.plainText.hasSuffix("Pending tell") })

        // Protect only live changes concurrent with that read. A later no-clock
        // snapshot must still refresh an existing step (for example after reconnect).
        await source.prepare([run("Updated receipt after reconnect", missingStep: true)], deferred: false)
        store.requestAgentMessages(conversation)
        let refresh = try #require(store.agentMessageReads[conversation])
        await refresh.value
        #expect(store.transcript(for: conversation).contains { $0.plainText.hasSuffix("Updated receipt after reconnect") })
    }

    /// cmux#66633: Settings > Chief > Show Subagents in Chief off hides every agents row of the Chief chat at once,
    /// and on brings them back; the agent's own chat still reads its messages while they are hidden.
    @Test func hidingAgentRowsTakesThemOutOfTheChiefTranscriptOnly() async throws {
        let source = DeferredAgentSnapshotSource()
        let store = HomeStore(source: source)
        store.start()
        defer { store.stop() }
        await waitUntil { store.isOnline && !store.rows.isEmpty }
        let conversation = ConversationID("conv_aziz")
        await store.open(conversation)
        await waitUntil { store.agentMessageReads[conversation] == nil }
        let question = try #require(store.transcript(for: conversation).first?.messageID)
        let chief = ParticipantID("agent_mux")
        let spawn = HomeAgentRun(conversation: conversation, id: "spawn", author: chief, turn: nil, answers: [question],
                                 revision: 1, messages: [
                                     .init(id: "spawn:a7:1", sequence: 1, revision: 1, peer: "a7", outgoing: true,
                                           text: "Title: Fix the feed", date: Date(timeIntervalSince1970: 100))
                                 ])
        await source.prepare([spawn], deferred: false)
        store.requestAgentMessages(conversation)
        let read = try #require(store.agentMessageReads[conversation])
        await read.value
        func agentRows() -> Int { store.transcript(for: conversation).filter { $0.agentMessage != nil }.count }
        #expect(agentRows() == 1)

        let before = store.transcriptVersion[conversation, default: 0]
        store.setShowsAgentRows(false)
        #expect(store.transcriptVersion[conversation, default: 0] > before)
        #expect(agentRows() == 0)
        #expect(store.transcript(for: conversation).first?.messageID == question)
        #expect(store.agentThread("a7", in: conversation)?.title == "Fix the feed")

        let hidden = store.transcriptVersion[conversation, default: 0]
        store.setShowsAgentRows(false)
        #expect(store.transcriptVersion[conversation, default: 0] == hidden)
        store.setShowsAgentRows(true)
        #expect(agentRows() == 1)
    }

    /// An agent the spawn answer queued behind the cap starts later with no word in the chat (a1019's open
    /// item, 2026-11-06): once the Chief's acpmux lists its session, its pill and its chat say Working at once,
    /// with no tell, report or session read. Its session ending later leaves it started.
    @Test func aQueuedAgentThatStartsSilentlySaysWorkingOnceItsSessionShows() async throws {
        let source = DeferredAgentSnapshotSource()
        let store = HomeStore(source: source)
        store.start()
        defer { store.stop() }
        await waitUntil { store.isOnline && !store.rows.isEmpty }
        let conversation = ConversationID("conv_aziz")
        await store.open(conversation)
        await waitUntil { store.agentMessageReads[conversation] == nil }
        let question = try #require(store.transcript(for: conversation).first?.messageID)
        let chief = ParticipantID("agent_mux")
        let spawn = HomeAgentRun(conversation: conversation, id: "spawn", author: chief, turn: nil, answers: [question],
                                 revision: 1, messages: [
                                     .init(id: "spawn:a1017:1", sequence: 1, revision: 1, peer: "a1017", outgoing: true,
                                           text: "Chief teleport indicator", date: Date(timeIntervalSince1970: 100), queued: true)
                                 ])
        await source.prepare([spawn], deferred: false)
        store.requestAgentMessages(conversation)
        let read = try #require(store.agentMessageReads[conversation])
        await read.value
        func pillStates() -> [HomeAgentMessageRow.PeerState] {
            store.transcript(for: conversation).compactMap(\.agentMessage).flatMap(\.peerStates)
        }
        #expect(store.agentThread("a1017", in: conversation)?.state == .queued)
        #expect(pillStates() == [.queued])

        let before = store.transcriptVersion[conversation, default: 0]
        #expect(store.agentsStarted(["a1017", "a3"]) == true)
        #expect(store.transcriptVersion[conversation, default: 0] > before)
        #expect(store.agentThread("a1017", in: conversation)?.state == .told)
        #expect(pillStates() == [.told])

        // Its session ends (the list no longer names it): it stays started, and nothing redraws.
        let after = store.transcriptVersion[conversation, default: 0]
        #expect(store.agentsStarted([]) == false)
        #expect(store.agentsStarted(["a3"]) == false)
        #expect(store.transcriptVersion[conversation, default: 0] == after)
        #expect(pillStates() == [.told])

        // Its session's start (the Chief's acpmux lane, user 2026-11-20): its pill counts from it, not from the tell.
        func pillStarts() -> [Date?] {
            store.transcript(for: conversation).compactMap(\.agentMessage).flatMap(\.peerStarted)
        }
        #expect(pillStarts() == [Date(timeIntervalSince1970: 100)])
        let session = Date(timeIntervalSince1970: 700)
        #expect(store.agentsStarted(["a1017"], startedAt: ["a1017": session]) == true)
        #expect(pillStarts() == [session])
        // The same start again changes nothing; a list without it keeps the start it had.
        #expect(store.agentsStarted(["a1017"], startedAt: ["a1017": session]) == false)
        #expect(store.agentsStarted([], startedAt: [:]) == false)
        #expect(pillStarts() == [session])
    }

    /// The owner's agent starts carry each session's start: the store reads them from ``HomeSource/agentStarts()``.
    @Test func theOwnersAgentStartsCarryEachSessionsStart() async throws {
        let source = MockHomeSource(options: .immediate)
        let session = Date(timeIntervalSince1970: 900)
        await source.setStartedAgents(HomeAgentStarts(peers: ["a7"], startedAt: ["a7": session]))
        var starts = await source.agentStarts().makeAsyncIterator()
        let first = await starts.next()
        #expect(first == HomeAgentStarts(peers: ["a7"], startedAt: ["a7": session]))
    }
}

private actor DeferredAgentSnapshotSource: HomeSource {
    let inner = MockHomeSource(options: .immediate)
    private var reports: [HomeAgentRun] = []
    private var deferred = false
    private var pending: CheckedContinuation<Void, Never>?
    private var started: CheckedContinuation<Void, Never>?

    func prepare(_ reports: [HomeAgentRun], deferred: Bool) {
        self.reports = reports
        self.deferred = deferred
    }

    func waitForRead() async {
        if pending != nil { return }
        await withCheckedContinuation { started = $0 }
    }

    func release() {
        pending?.resume()
        pending = nil
    }

    func agentRuns(of conversation: ConversationID, window: HomeAgentRunWindow) async -> [HomeAgentRun] {
        let snapshot = reports
        if deferred {
            deferred = false
            await withCheckedContinuation {
                pending = $0
                started?.resume()
                started = nil
            }
        }
        return snapshot
    }
    func events() async -> AsyncStream<HomeEvent> { await inner.events() }
    func inbox() async throws -> InboxSnapshot { try await inner.inbox() }
    func snapshot(of conversation: ConversationID, tail: Int) async throws -> ConversationPage {
        try await inner.snapshot(of: conversation, tail: tail)
    }
    func history(of conversation: ConversationID, before seq: Seq, limit: Int) async throws -> [Message] {
        try await inner.history(of: conversation, before: seq, limit: limit)
    }
    func search(_ query: String, limit: Int) async throws -> [HomeSearchHit] { try await inner.search(query, limit: limit) }
    func resolve(_ contact: ContactAddress) async throws -> ContactResolution { try await inner.resolve(contact) }
    func submit(_ intent: HomeIntent) async throws -> HomeOpResult { try await inner.submit(intent) }
}
