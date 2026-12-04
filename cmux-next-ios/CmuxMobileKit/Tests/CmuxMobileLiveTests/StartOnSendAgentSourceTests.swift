@testable import CmuxMobileAgentChat
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileLive

/// An agent tab no one sent a message in: the phone's first message starts its chat on the Mac
/// (`agent-session-start`), shows at once, and is never lost (I28).
@MainActor
@Suite struct StartOnSendAgentSourceTests {
    /// The bound session's source: what the queued messages reach.
    @MainActor
    final class SessionSink: AgentSessionSource {
        let summary = SessionSink.summaryValue
        static let summaryValue = AgentSessionSummary(id: "s7", name: "Chat", harness: "claude", agentName: "Claude",
                                                      cwd: "/Users/me/app", workspaceTitle: "app", macName: "MacBook Pro")
        var sent: [AgentClientIntent] = []
        func events() -> AsyncStream<AgentSessionEvent> { AsyncStream { $0.finish() } }
        func send(_ intent: AgentClientIntent) { sent.append(intent) }
        var promptIDs: [String] {
            sent.compactMap { if case .prompt(_, _, _, let id, _) = $0 { id } else { nil } }
        }
    }

    /// Scripted Mac: each start answers the next result (or throws), after `gate` opens.
    @MainActor
    final class Mac {
        var results: [Result<AppTabStartResult, any Error>]
        var starts = 0
        /// `homeConfirmed` of each start, in order.
        var homeConfirmations: [Bool] = []
        var trusts: [(String, Bool)] = []
        var waits = 0
        var gate: CheckedContinuation<Void, Never>?
        var holdStarts = false
        let sink = SessionSink()

        init(_ results: [Result<AppTabStartResult, any Error>]) { self.results = results }

        func hooks() -> StartOnSendAgentSource.Hooks {
            StartOnSendAgentSource.Hooks(
                start: { [self] homeConfirmed in
                    starts += 1
                    homeConfirmations.append(homeConfirmed)
                    if holdStarts { await withCheckedContinuation { gate = $0 } }
                    return try results.removeFirst().get()
                },
                trust: { [self] cwd, trusted in trusts.append((cwd, trusted)) },
                sessionSource: { [self] _ in sink },
                waitForMac: { [self] in
                    waits += 1
                    return true
                })
        }

        func release() {
            holdStarts = false
            gate?.resume()
            gate = nil
        }
    }

    struct Refused: Error, LocalizedError {
        var errorDescription: String? { "the folder is gone" }
    }

    private func source(_ mac: Mac, supported: Bool = true) -> StartOnSendAgentSource {
        StartOnSendAgentSource(summary: SessionSink.summaryValue, macName: "MacBook Pro", supported: supported, hooks: mac.hooks())
    }

    private func prompt(_ text: String, _ id: String) -> AgentClientIntent {
        .prompt(text: text, attachments: [], steer: false, promptID: id, resend: false)
    }

    /// The chat's store on `source`: it reads the source's events itself, as the app's does (a
    /// second reader here applied each event twice). The task only keeps the call sites' shape.
    private func store(_ source: StartOnSendAgentSource) -> (AgentChatStore, Task<Void, Never>) {
        (AgentChatStore(source: source), Task {})
    }

    private func waitUntil(attempts: Int = 300, _ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<attempts where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition())
    }

    @Test func theFirstMessageShowsAtOnceWithStartingThenGoesToTheStartedChat() async throws {
        let mac = Mac([.success(.bound(session: "sess-1"))])
        mac.holdStarts = true
        let source = source(mac)
        let (store, task) = store(source)
        defer { task.cancel() }
        source.send(prompt("Fix the build", "p1"))
        // Shown before the Mac answered: the person's message, running, "Starting Claude…".
        try await waitUntil { store.turns.count == 1 }
        #expect(store.turns.first?.prompt == "Fix the build")
        #expect(store.turns.first?.status == .running)
        #expect(store.startLabels["start-p1"] == AgentStartCopy.starting("Claude"))
        #expect(mac.sink.sent.isEmpty)
        try await waitUntil { mac.gate != nil }
        mac.release()
        try await waitUntil { mac.sink.promptIDs == ["p1"] }
        #expect(source.phase == .bound(session: "sess-1"))
        #expect(store.startLabels["start-p1"] == nil)
    }

    @Test func messagesSentWhileItStartsQueueInOrderAndAResendGoesOnce() async throws {
        let mac = Mac([.success(.bound(session: "sess-1"))])
        mac.holdStarts = true
        let source = source(mac)
        let (store, task) = store(source)
        defer { task.cancel() }
        source.send(prompt("one", "p1"))
        source.send(prompt("two", "p2"))
        source.send(.prompt(text: "one", attachments: [], steer: false, promptID: "p1", resend: true))
        source.send(prompt("three", "p3"))
        try await waitUntil { store.queue.count == 2 }
        #expect(store.queue.map(\.id) == ["p2", "p3"])
        try await waitUntil { mac.gate != nil }
        mac.release()
        try await waitUntil { mac.sink.promptIDs.count == 3 }
        #expect(mac.sink.promptIDs == ["p1", "p2", "p3"])
        #expect(mac.starts == 1)
        // After the start, a message goes straight to the chat.
        source.send(prompt("four", "p4"))
        #expect(mac.sink.promptIDs == ["p1", "p2", "p3", "p4"])
    }

    @Test func anUntrustedFolderAsksInTheChatAndTrustStartsAgain() async throws {
        let mac = Mac([.success(.untrusted(cwd: "/Users/me/app")), .success(.bound(session: "sess-2"))])
        let source = source(mac)
        let (store, task) = store(source)
        defer { task.cancel() }
        source.send(prompt("hello", "p1"))
        try await waitUntil { store.pendingPermission != nil }
        let ask = try #require(store.pendingPermission?.request)
        #expect(ask.heading == AgentStartCopy.trustTitle("app"))
        #expect(ask.toolCall.title == AgentStartCopy.trustBody("MacBook Pro"))
        #expect(ask.options.map(\.id) == ["trust", "dont-trust"])
        #expect(mac.sink.sent.isEmpty)
        store.respond(to: ask, option: ask.options.first)
        try await waitUntil { mac.sink.promptIDs == ["p1"] }
        #expect(mac.trusts.count == 1)
        #expect(mac.trusts.first?.0 == "/Users/me/app")
        #expect(mac.trusts.first?.1 == true)
        #expect(mac.starts == 2)
    }

    @Test func dontTrustGivesTheMessageBack() async throws {
        let mac = Mac([.success(.untrusted(cwd: "/Users/me/app"))])
        let source = source(mac)
        let (store, task) = store(source)
        defer { task.cancel() }
        source.send(prompt("hello", "p1"))
        try await waitUntil { store.pendingPermission != nil }
        let ask = try #require(store.pendingPermission?.request)
        store.respond(to: ask, option: ask.options.last)
        try await waitUntil { store.returnedDraft != nil }
        #expect(store.returnedDraft?.text == "hello")
        #expect(store.returnedDraft?.promptID == "p1")
        #expect(mac.trusts.first?.1 == false)
        #expect(store.turns.isEmpty)
        #expect(store.clientError == AgentStartCopy.notTrusted("app"))
        #expect(mac.sink.sent.isEmpty)
    }

    @Test func theHomeFolderAsksTheMacsQuestionAndUseHomeStartsWithItConfirmed() async throws {
        let mac = Mac([.success(.homeUnconfirmed(cwd: "/Users/me")), .success(.bound(session: "sess-3"))])
        let source = source(mac)
        let (store, task) = store(source)
        defer { task.cancel() }
        source.send(prompt("hello", "p1"))
        try await waitUntil { store.pendingPermission != nil }
        let ask = try #require(store.pendingPermission?.request)
        #expect(ask.heading == AgentStartCopy.homeTitle)
        #expect(ask.toolCall.title == AgentStartCopy.homeBody)
        #expect(ask.cwd == "/Users/me")
        #expect(ask.options.map(\.id) == ["use-home", "dont-start"])
        #expect(ask.options.map(\.name) == [AgentStartCopy.useHome, AgentStartCopy.dontStart])
        #expect(mac.sink.sent.isEmpty)
        // A message sent while the question is open waits behind it; it does not start again.
        source.send(prompt("and this", "p2"))
        #expect(mac.starts == 1)
        store.respond(to: ask, option: ask.options.first)
        try await waitUntil { mac.sink.promptIDs == ["p1", "p2"] }
        #expect(mac.homeConfirmations == [false, true])
        #expect(mac.trusts.isEmpty)
    }

    @Test func dontStartInHomeGivesTheMessageBack() async throws {
        let mac = Mac([.success(.homeUnconfirmed(cwd: "/Users/me"))])
        let source = source(mac)
        let (store, task) = store(source)
        defer { task.cancel() }
        source.send(prompt("hello", "p1"))
        try await waitUntil { store.pendingPermission != nil }
        let ask = try #require(store.pendingPermission?.request)
        store.respond(to: ask, option: ask.options.last)
        try await waitUntil { store.returnedDraft != nil }
        #expect(store.returnedDraft?.text == "hello")
        #expect(mac.starts == 1)
        #expect(mac.sink.sent.isEmpty)
        #expect(source.phase == .idle)
    }

    @Test func aMacThatAsksAboutHomeAgainAfterYesGivesTheMessageBack() async throws {
        let mac = Mac([.success(.homeUnconfirmed(cwd: "/Users/me")), .success(.homeUnconfirmed(cwd: "/Users/me"))])
        let source = source(mac)
        let (store, task) = store(source)
        defer { task.cancel() }
        source.send(prompt("hello", "p1"))
        try await waitUntil { store.pendingPermission != nil }
        let ask = try #require(store.pendingPermission?.request)
        store.respond(to: ask, option: ask.options.first)
        try await waitUntil { store.returnedDraft != nil }
        #expect(store.returnedDraft?.text == "hello")
        #expect(mac.starts == 2)
    }

    @Test func aFolderAboveHomeGivesTheMessageBackWithTheMacsWords() async throws {
        let refusal: [String: Any] = ["ok": false, "error_code": "agent_session.above_home", "error": "above home",
                                      "data": ["cwd": "/Users"]]
        let thrown = #expect(throws: WorkspaceCreationError.self) {
            try LiveWorkspaceCreationBackend.appTabStartResult(reply(refusal), cwd: nil, bound: nil)
        }
        #expect(thrown?.message == AgentStartCopy.aboveHome("/Users"))
        let mac = Mac([.failure(try #require(thrown))])
        let source = source(mac)
        let (store, task) = store(source)
        defer { task.cancel() }
        source.send(prompt("hello", "p1"))
        try await waitUntil { store.returnedDraft != nil }
        #expect(store.returnedDraft?.text == "hello")
        #expect(store.turns.isEmpty)
        #expect(store.clientError == AgentStartCopy.failed(AgentStartCopy.aboveHome("/Users")))
    }

    @Test func aFailedStartGivesEveryWaitingMessageBack() async throws {
        let mac = Mac([.failure(Refused())])
        mac.holdStarts = true
        let source = source(mac)
        let (store, task) = store(source)
        defer { task.cancel() }
        source.send(prompt("one", "p1"))
        source.send(prompt("two", "p2"))
        try await waitUntil { mac.gate != nil }
        mac.release()
        try await waitUntil { store.returnedDraft?.text.contains("two") == true }
        #expect(store.returnedDraft?.text == "one\n\ntwo")
        // No failed turn with a Retry that has no chat to ask: the messages are the draft again.
        #expect(store.turns.isEmpty)
        #expect(store.queue.isEmpty)
        #expect(store.clientError == AgentStartCopy.failed("the folder is gone"))
        #expect(source.waiting.isEmpty)
    }

    @Test func anOfflineMacHoldsTheMessagesAndSendsThemWhenItIsBack() async throws {
        let mac = Mac([.success(.offline), .success(.offline), .success(.bound(session: "sess-3"))])
        let source = source(mac)
        let (store, task) = store(source)
        defer { task.cancel() }
        source.send(prompt("hi", "p1"))
        try await waitUntil { mac.sink.promptIDs == ["p1"] }
        #expect(mac.waits == 2)
        #expect(mac.starts == 3)
        #expect(store.returnedDraft == nil)
    }

    @Test func aMacThatStaysOfflineGivesTheMessagesBack() async throws {
        let mac = Mac(Array(repeating: .success(.offline), count: 3))
        let source = source(mac)
        source.macWaits = 2
        let (store, task) = store(source)
        defer { task.cancel() }
        source.send(prompt("hi", "p1"))
        try await waitUntil { store.returnedDraft != nil }
        #expect(store.returnedDraft?.text == "hi")
        #expect(store.clientError == AgentStartCopy.offline("MacBook Pro"))
    }

    @Test func anOlderMacKeepsTheDraftWithTheOldBanner() async throws {
        let mac = Mac([])
        let source = source(mac, supported: false)
        let (store, task) = store(source)
        defer { task.cancel() }
        try await waitUntil { store.clientError != nil }
        #expect(store.clientError == AgentStartCopy.notStarted(agent: "Claude", mac: "MacBook Pro"))
        source.send(prompt("hi", "p1"))
        try await waitUntil { store.returnedDraft != nil }
        #expect(store.returnedDraft?.text == "hi")
        #expect(mac.starts == 0)
    }

    @Test func anUnsupportedAnswerGivesTheMessageBack() async throws {
        let mac = Mac([.success(.unsupported)])
        let source = source(mac)
        let (store, task) = store(source)
        defer { task.cancel() }
        source.send(prompt("hi", "p1"))
        try await waitUntil { store.returnedDraft != nil }
        #expect(store.clientError == AgentStartCopy.notStarted(agent: "Claude", mac: "MacBook Pro"))
    }

    @Test func stopBeforeTheChatStartedGivesTheMessagesBack() async throws {
        let mac = Mac([.success(.bound(session: "sess-1"))])
        mac.holdStarts = true
        let source = source(mac)
        let (store, task) = store(source)
        defer { task.cancel() }
        source.send(prompt("one", "p1"))
        try await waitUntil { mac.gate != nil }
        source.send(.cancel)
        try await waitUntil { store.returnedDraft != nil }
        #expect(store.returnedDraft?.text == "one")
        mac.release()
        try await Task.sleep(for: .milliseconds(50))
        #expect(mac.sink.sent.isEmpty)
    }

    @Test func aLaterReaderSeesWhatIsWaiting() async throws {
        let mac = Mac([.success(.bound(session: "sess-1"))])
        mac.holdStarts = true
        let source = source(mac)
        source.send(prompt("one", "p1"))
        source.send(prompt("two", "p2"))
        let (store, task) = store(source)
        defer { task.cancel() }
        try await waitUntil { store.turns.count == 1 && store.queue.count == 1 }
        #expect(store.turns.first?.prompt == "one")
        #expect(store.queue.first?.id == "p2")
        try await waitUntil { mac.gate != nil }
        mac.release()
    }

    // MARK: The daemon's answers

    private func reply(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    @Test func theStartAnswerReadsAsBoundUntrustedUnsupportedOrARefusal() throws {
        typealias B = LiveWorkspaceCreationBackend
        #expect(try B.appTabStartResult(reply(["ok": true, "data": ["session": "s1", "surface": 4]]), cwd: nil, bound: nil)
            == .bound(session: "s1"))
        #expect(try B.appTabStartResult(reply(["ok": false, "error_code": "agent_session.bound", "error": "bound"]), cwd: nil, bound: "s2")
            == .bound(session: "s2"))
        #expect(try B.appTabStartResult(reply(["ok": false, "error_code": "agent_session.untrusted_folder",
                                               "data": ["cwd": "/Users/me/app"]]), cwd: "/x", bound: nil)
            == .untrusted(cwd: "/Users/me/app"))
        #expect(try B.appTabStartResult(reply(["ok": false, "error_code": "agent_session.untrusted_folder"]), cwd: "/x", bound: nil)
            == .untrusted(cwd: "/x"))
        #expect(try B.appTabStartResult(reply(["ok": false, "error_code": "forbidden", "error": "no"]), cwd: nil, bound: nil)
            == .unsupported)
        #expect(try B.appTabStartResult(reply(["ok": false, "error_code": "agent_session.home_unconfirmed",
                                               "data": ["cwd": "/Users/me"]]), cwd: nil, bound: nil)
            == .homeUnconfirmed(cwd: "/Users/me"))
        for code in ["agent_session.unknown_tab", "agent_session.bad_request"] {
            #expect(throws: WorkspaceCreationError.self) {
                try B.appTabStartResult(reply(["ok": false, "error_code": code, "error": "nope", "data": ["field": "surface"]]),
                                        cwd: nil, bound: nil)
            }
        }
        #expect(throws: WorkspaceCreationError.self) {
            try B.appTabStartResult(reply(["ok": false, "error_code": "agent_session.limit", "error": "busy"]), cwd: nil, bound: nil)
        }
    }

    @Test func theStartNamesTheTabsPicksAndAHomeFolderIsThePersonsChoice() {
        let params = LiveWorkspaceCreationBackend.appTabStartParams(surface: 9, harness: "codex", model: "gpt-5.5", cwd: "/Users/me")
        #expect(params["surface"] as? Int == 9)
        #expect(params["harness"] as? String == "codex")
        #expect(params["model"] as? String == "gpt-5.5")
        #expect(params["cwd"] as? String == "/Users/me")
        // A home folder is the person's yes to the Mac's question, never assumed.
        #expect(params["home_confirmed"] == nil)
        let confirmed = LiveWorkspaceCreationBackend.appTabStartParams(surface: 9, harness: nil, model: nil, cwd: nil, homeConfirmed: true)
        #expect(confirmed["home_confirmed"] as? Bool == true)
        #expect(confirmed["cwd"] == nil)
        let bare = LiveWorkspaceCreationBackend.appTabStartParams(surface: 9, harness: "", model: nil, cwd: "~/app")
        #expect(bare.keys.sorted() == ["surface"])
    }

    @Test func underTheMacsRulesANewChatNamesNoAskingPolicy() {
        let mac = LiveWorkspaceCreationBackend.sessionNewParams(cwd: "/a", harness: "claude", appRules: true)
        #expect(mac["_meta"]?["acpmux"]?["policy"] == nil)
        #expect(mac["_meta"]?["acpmux"]?["harness"] == .string("claude"))
        let older = LiveWorkspaceCreationBackend.sessionNewParams(cwd: "/a", harness: "claude", appRules: false)
        #expect(older["_meta"]?["acpmux"]?["policy"] == .string("ask"))
    }

    @Test func underTheMacsRulesEveryModeIsOffered() {
        let modes = ["default", "acceptEdits", "plan", "bypassPermissions"].map { ACPMode(id: $0, name: $0) }
        #expect(ACPMode.phoneChoices(modes, current: "default", fullAccess: true, appRules: true).map(\.id)
            == ["default", "acceptEdits", "plan", "bypassPermissions"])
        #expect(ACPMode.phoneChoices(modes, current: "default", fullAccess: false).map(\.id) == ["default", "plan"])
    }

    @Test func anInitializeReplyTellsTheMacsRules() {
        #expect(AcpmuxHub.servesAppRules(.object(["_meta": .object(["acpmux": .object(["appRules": .bool(true)])])])))
        #expect(AcpmuxHub.servesAppRules(.object(["appRules": .bool(true)])))
        #expect(!AcpmuxHub.servesAppRules(.object(["_meta": .object(["acpmux": .object(["fullAccess": .bool(true)])])])))
    }

    @Test func anyAbsoluteFolderIsAChatFolderButNotOneThatClimbs() {
        #expect(LiveWorkspaceCreationBackend.absoluteFolder("/Users/me/x") == "/Users/me/x")
        #expect(LiveWorkspaceCreationBackend.absoluteFolder("~/x") == nil)
        #expect(LiveWorkspaceCreationBackend.absoluteFolder("/Users/me/../x") == nil)
    }
}
