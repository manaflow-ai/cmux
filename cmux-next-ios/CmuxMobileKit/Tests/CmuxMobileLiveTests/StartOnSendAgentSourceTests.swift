@testable import CmuxMobileAgentChat
import CmuxMobileModel
import CmuxMobileTransport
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

        /// The folders the person trusted from the phone (`acp.trust.set`), and the Mac's refusal
        /// of that answer, if any.
        var trusted: [String] = []
        /// `homeConfirmed` of each Trust Folder, in order.
        var trustHomeConfirmations: [Bool] = []
        var trustRefusal: (any Error)?
        /// The folders the person marked Don't Trust (acpmux `acp.trust.get`'s own decision).
        var distrusted: Set<String> = []

        /// ``hooks()`` with the phone's Trust Folder (T45: the trust question is answered here).
        func trustingHooks() -> StartOnSendAgentSource.Hooks {
            StartOnSendAgentSource.Hooks(
                startWith: { [self] homeConfirmed, _ in
                    starts += 1
                    homeConfirmations.append(homeConfirmed)
                    return try results.removeFirst().get()
                },
                sessionSource: { [self] _ in sink },
                waitForMac: { true },
                trust: { [self] cwd, homeConfirmed in
                    if let trustRefusal { throw trustRefusal }
                    trusted.append(cwd)
                    trustHomeConfirmations.append(homeConfirmed)
                },
                markedUntrusted: { [self] cwd in distrusted.contains(cwd) })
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
        // The store reads the source's events on its own: the cleared label lands a hop later.
        try await waitUntil { store.startLabels["start-p1"] == nil }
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

    /// A source with no way to answer the trust question (no hook): the messages come back.
    @Test func anUntrustedFolderWithNoTrustAnswerGivesTheMessageBack() async throws {
        let mac = Mac([.success(.untrusted(cwd: "/Users/me/app"))])
        let source = source(mac)
        let (store, task) = store(source)
        defer { task.cancel() }
        source.send(prompt("hello", "p1"))
        source.send(prompt("again", "p2"))
        // Both messages come back, one event each: wait for the second, not only the first.
        try await waitUntil { store.returnedDraft?.text == "hello\n\nagain" }
        // The messages leave the transcript (they never ran) and come back with why.
        #expect(store.turns.isEmpty)
        #expect(store.queue.isEmpty)
        #expect(store.clientError == AgentStartCopy.notTrusted("app"))
        #expect(store.pendingPermission == nil)
        #expect(mac.starts == 1)
        #expect(mac.sink.sent.isEmpty)
    }

    /// T45 (Aziz: "Everything should be allowed by default"): the Mac's own trust
    /// question shows in the chat and is answered here; Trust Folder records it on the Mac and the
    /// chat starts, with no trip to the Mac.
    @Test func anUntrustedFolderAsksTheTrustQuestionHereAndTrustStartsTheChat() async throws {
        let mac = Mac([.success(.untrusted(cwd: "/Users/me/app")), .success(.bound(session: "sess-9"))])
        let source = StartOnSendAgentSource(summary: SessionSink.summaryValue, macName: "MacBook Pro", supported: true,
                                            hooks: mac.trustingHooks())
        let (store, task) = store(source)
        defer { task.cancel() }
        source.send(prompt("hello", "p1"))
        try await waitUntil { store.pendingPermission != nil }
        let ask = try #require(store.pendingPermission?.request)
        #expect(ask.heading == AgentStartCopy.trustTitle)
        #expect(ask.cwd == "/Users/me/app")
        #expect(ask.options.map(\.name) == [AgentStartCopy.trustFolder, AgentStartCopy.notNow])
        #expect(mac.trusted.isEmpty, "nothing is trusted before the person answers")
        store.respond(to: ask, option: ask.options.first)
        try await waitUntil { mac.sink.promptIDs == ["p1"] }
        #expect(mac.trusted == ["/Users/me/app"])
        #expect(mac.starts == 2)
        #expect(source.phase == .bound(session: "sess-9"))
    }

    @Test func notNowOnTheTrustQuestionGivesTheMessageBackAndTrustsNothing() async throws {
        let mac = Mac([.success(.untrusted(cwd: "/Users/me/app"))])
        let source = StartOnSendAgentSource(summary: SessionSink.summaryValue, macName: "MacBook Pro", supported: true,
                                            hooks: mac.trustingHooks())
        let (store, task) = store(source)
        defer { task.cancel() }
        source.send(prompt("hello", "p1"))
        try await waitUntil { store.pendingPermission != nil }
        let ask = try #require(store.pendingPermission?.request)
        store.respond(to: ask, option: ask.options.last)
        try await waitUntil { store.returnedDraft != nil }
        #expect(store.returnedDraft?.text == "hello")
        #expect(store.clientError == AgentStartCopy.notTrusted("app"))
        #expect(mac.trusted.isEmpty)
        #expect(mac.starts == 1)
    }

    /// T45 post-merge review: the Mac's pane keeps a folder the person marked Don't Trust open with
    /// its receipt and Trust Folder (webviews TrustAsk), so the phone does too: "You marked app
    /// Don't Trust" with Trust Folder and Not Now. Trust Folder records `trusted` and the chat starts.
    @Test func aFolderMarkedDontTrustAsksWithTheMacsReceiptAndTrustStartsTheChat() async throws {
        let mac = Mac([.success(.untrusted(cwd: "/Users/me/app")), .success(.bound(session: "sess-9"))])
        mac.distrusted = ["/Users/me/app"]
        let source = StartOnSendAgentSource(summary: SessionSink.summaryValue, macName: "MacBook Pro", supported: true,
                                            hooks: mac.trustingHooks())
        let (store, task) = store(source)
        defer { task.cancel() }
        source.send(prompt("hello", "p1"))
        try await waitUntil { store.pendingPermission != nil }
        let ask = try #require(store.pendingPermission?.request)
        #expect(ask.heading == AgentStartCopy.markedTitle("app"))
        #expect(ask.toolCall.title == AgentStartCopy.markedBody)
        #expect(ask.options.map(\.name) == [AgentStartCopy.trustFolder, AgentStartCopy.notNow])
        #expect(store.returnedDraft == nil, "the message waits for the answer")
        #expect(mac.trusted.isEmpty, "nothing is trusted before the person answers")
        store.respond(to: ask, option: ask.options.first)
        try await waitUntil { mac.sink.promptIDs == ["p1"] }
        #expect(mac.trusted == ["/Users/me/app"])
        #expect(mac.starts == 2)
        #expect(source.phase == .bound(session: "sess-9"))
    }

    /// Not Now on a marked folder's receipt: the message comes back and nothing is trusted.
    @Test func notNowOnAMarkedFoldersReceiptGivesTheMessageBack() async throws {
        let mac = Mac([.success(.untrusted(cwd: "/Users/me/app"))])
        mac.distrusted = ["/Users/me/app"]
        let source = StartOnSendAgentSource(summary: SessionSink.summaryValue, macName: "MacBook Pro", supported: true,
                                            hooks: mac.trustingHooks())
        let (store, task) = store(source)
        defer { task.cancel() }
        source.send(prompt("hello", "p1"))
        try await waitUntil { store.pendingPermission != nil }
        let ask = try #require(store.pendingPermission?.request)
        store.respond(to: ask, option: ask.options.last)
        try await waitUntil { store.returnedDraft != nil }
        #expect(store.clientError == AgentStartCopy.notTrusted("app"))
        #expect(mac.trusted.isEmpty)
        #expect(mac.starts == 1)
    }

    /// Don't Trust is acpmux's own decision (`decided`) at `untrusted`; an agent's own level, a
    /// folder nobody answered for and a trusted one are not, so those still get the question.
    @Test func dontTrustIsAcpmuxsOwnUntrustedDecision() async throws {
        let answers = [
            "/marked": #"{"cwd":"/marked","level":"untrusted","decided":true,"harnesses":{"claude":"unknown","codex":"unknown"}}"#,
            "/agent": #"{"cwd":"/agent","level":"untrusted","decided":false,"harnesses":{"claude":"unknown","codex":"untrusted"}}"#,
            "/unknown": #"{"cwd":"/unknown","level":"unknown","decided":false,"harnesses":{"claude":"unknown","codex":"unknown"}}"#,
            "/trusted": #"{"cwd":"/trusted","level":"trusted","decided":true,"harnesses":{"claude":"unknown","codex":"unknown"}}"#,
        ]
        let link = MockMacLink { _, data in
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = object["method"] as? String else { return [] }
            let id = object["id"].map { "\($0)" } ?? "null"
            let cwd = (object["params"] as? [String: Any])?["cwd"] as? String ?? ""
            let result: String
            switch method {
            case "initialize": result = #"{"protocolVersion":1}"#
            case "_acpmux/watch": result = #"{"sessions":[]}"#
            case "acp.trust.get": result = answers[cwd] ?? "{}"
            default: result = "{}"
            }
            return [Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8)]
        }
        let hub = AcpmuxHub()
        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        #expect(try await hub.isMarkedUntrusted("/marked"))
        for cwd in ["/agent", "/unknown", "/trusted"] {
            #expect(try await hub.isMarkedUntrusted(cwd) == false, "\(cwd)")
        }
    }

    /// The Mac refuses the trust answer (a phone whose Full access the person turned off): its
    /// own words come back with the message, never a notice of the phone's.
    @Test func aRefusedTrustAnswerShowsTheMacsRefusal() async throws {
        let mac = Mac([.success(.untrusted(cwd: "/Users/me/app"))])
        mac.trustRefusal = Refused()
        let source = StartOnSendAgentSource(summary: SessionSink.summaryValue, macName: "MacBook Pro", supported: true,
                                            hooks: mac.trustingHooks())
        let (store, task) = store(source)
        defer { task.cancel() }
        source.send(prompt("hello", "p1"))
        try await waitUntil { store.pendingPermission != nil }
        let ask = try #require(store.pendingPermission?.request)
        store.respond(to: ask, option: ask.options.first)
        try await waitUntil { store.returnedDraft != nil }
        #expect(store.clientError == AgentStartCopy.failed("the folder is gone"))
        #expect(mac.starts == 1)
    }

    /// A phone whose Full access is off on the Mac: the Mac takes no trust answer from it
    /// (acpmux `trust.remote`), which the trust hook (``LiveWorkspaceCreationBackend/trustAppTabFolder(_:tabID:macID:homeConfirmed:)``)
    /// says in the person's words, as for anyone: the message comes back with them, never "try
    /// again", and the start is not asked again.
    @Test func aTrustAnswerTheMacKeepsToItselfSaysItWasntRecorded() async throws {
        let mac = Mac([.success(.untrusted(cwd: "/Users/me/app"))])
        mac.trustRefusal = Self.trustKeptOnMac
        let source = StartOnSendAgentSource(summary: SessionSink.summaryValue, macName: "MacBook Pro", supported: true,
                                            hooks: mac.trustingHooks())
        let (store, task) = store(source)
        defer { task.cancel() }
        source.send(prompt("hello", "p1"))
        try await waitUntil { store.pendingPermission != nil }
        let ask = try #require(store.pendingPermission?.request)
        store.respond(to: ask, option: ask.options.first)
        try await waitUntil { store.returnedDraft != nil }
        #expect(store.returnedDraft?.text == "hello")
        #expect(store.clientError == AgentStartCopy.failed(AgentStartCopy.trustNotRecorded("MacBook Pro")))
        #expect(mac.trusted.isEmpty)
        #expect(mac.starts == 1)
    }

    /// What the trust hook throws for acpmux's `trust.remote` (Full access off on the Mac), on
    /// either route (``LiveWorkspaceCreationBackend/trustRefused(_:folder:)``).
    static let trustKeptOnMac = WorkspaceCreationError(AgentStartCopy.trustNotRecorded("MacBook Pro"), isForPerson: true)

    /// A folder outside the Mac's Web roots (a phone whose Full access is off there): the start's
    /// refusal reads as the Mac's words for a folder a chat can't start in; with no folder known,
    /// the Mac's refusal as it comes.
    @Test func aStartOutsideTheMacsWebRootsSaysTheChatCantStartThere() throws {
        let refusal: [String: Any] = ["ok": false, "error_code": "agent_session.refused",
                                      "error": "acpmux refused the request (remote.cwd_outside_roots)",
                                      "data": ["reason": "remote.cwd_outside_roots"]]
        let thrown = #expect(throws: WorkspaceCreationError.self) {
            try LiveWorkspaceCreationBackend.appTabStartResult(reply(refusal), cwd: "/Users/me/elsewhere", bound: nil)
        }
        #expect(thrown?.message == AgentStartCopy.aboveHome("/Users/me/elsewhere"))
        let unknown = #expect(throws: WorkspaceCreationError.self) {
            try LiveWorkspaceCreationBackend.appTabStartResult(reply(refusal), cwd: nil, bound: nil)
        }
        #expect(unknown?.message.hasPrefix("The Mac didn't start the chat") == true)
    }

    /// The Mac's refusals of this iPhone's agent chats, read from `data.reason` whatever
    /// `error_code` says: the person removed the phone from the Mac (`device.revoked`), its daemon
    /// is older than the phone's lane (`daemon.outdated`, an older Mac's mobile host's
    /// `not_trusted`), or its cmux is finishing an update: its agent service still the one from
    /// before the update (`acpmux.outdated`, the daemon's `agent_session.not_trusted`), its daemon
    /// restarting (`daemon.updating`, the mobile host's `not_trusted`); or Chief's lane there
    /// takes this iPhone's chats only with Full access on (`chief.separate_agent_service`,
    /// `chief.owner_outdated`, the mobile host's `not_trusted`) or could not confirm this iPhone's
    /// access (`chief.access_unconfirmed`, the same). Each carries the Mac's English, which never
    /// shows on the phone.
    static let macRefusals: [(reason: String, code: String, english: String)] = [
        ("device.revoked", "agent_session.not_trusted", "this phone was removed from this Mac"),
        ("daemon.outdated", "not_trusted", "this Mac's cmux daemon is older than this phone's lane"),
        ("acpmux.outdated", "agent_session.not_trusted", "cmux on this Mac is finishing an update"),
        ("daemon.updating", "not_trusted", "cmux on this Mac is finishing an update"),
        ("chief.separate_agent_service", "not_trusted",
         "Chief on this Mac runs on a separate agent service and takes this phone's agent chats only while its Full access is on"),
        ("chief.owner_outdated", "not_trusted",
         "an older cmux runs Chief on this Mac and takes this phone's agent chats only while its Full access is on"),
        ("chief.access_unconfirmed", "not_trusted",
         "cmux on this Mac couldn't confirm this phone's access; open cmux on the Mac"),
    ]

    /// What the phone says for a refusal in ``macRefusals`` (not `daemon.outdated`'s start, which is
    /// ``AppTabStartResult/unsupported``), naming `mac` when it knows it.
    static func said(_ reason: String, mac: String?) -> String? {
        switch reason {
        case AgentStartCopy.removedReason: AgentStartCopy.removed(mac)
        case "daemon.updating", "acpmux.outdated": AgentStartCopy.updating(mac)
        case AgentStartCopy.chiefSeparateReason: AgentStartCopy.chiefSeparate(mac)
        case AgentStartCopy.chiefOwnerOutdatedReason: AgentStartCopy.chiefOwnerOutdated(mac)
        case AgentStartCopy.chiefUnconfirmedReason: AgentStartCopy.chiefUnconfirmed(mac)
        default: nil
        }
    }

    /// A start the Mac still refuses for this iPhone (past the quiet tries for an update) reads in
    /// the phone's words, naming the Mac when the phone knows its name: a removed phone says so, a
    /// Mac finishing an update says so, an older daemon there reads as a Mac
    /// to update, Chief's lane says why it takes this iPhone's chats only with Full access on.
    @Test func aStartTheMacRefusesForThisIPhoneIsNeverTheMacsEnglish() throws {
        typealias B = LiveWorkspaceCreationBackend
        for refusal in Self.macRefusals {
            let answer = reply(["ok": false, "error_code": refusal.code, "error": refusal.english,
                                "data": ["reason": refusal.reason]])
            guard refusal.reason != "daemon.outdated" else {
                // The start's own "Update cmux on <Mac> to start this chat" (``AgentStartCopy/update(_:)``).
                #expect(try B.appTabStartResult(answer, cwd: "/Users/me/app", bound: nil, mac: "MacBook Pro") == .unsupported)
                continue
            }
            let named = #expect(throws: WorkspaceCreationError.self, "\(refusal.reason)") {
                try B.appTabStartResult(answer, cwd: "/Users/me/app", bound: nil, mac: "MacBook Pro")
            }
            #expect(named?.message == Self.said(refusal.reason, mac: "MacBook Pro"), "\(refusal.reason)")
            #expect(named?.isForPerson == true, "\(refusal.reason)")
            #expect(named?.message.contains(refusal.english) == false, "\(refusal.reason)")
            #expect(named?.message.hasPrefix("The Mac didn't start the chat") == false, "\(refusal.reason)")
            let unnamed = #expect(throws: WorkspaceCreationError.self, "\(refusal.reason)") {
                try B.appTabStartResult(answer, cwd: nil, bound: nil)
            }
            #expect(unnamed?.message == Self.said(refusal.reason, mac: nil), "\(refusal.reason)")
            #expect(unnamed?.message.contains(refusal.english) == false, "\(refusal.reason)")
        }
    }

    /// The same refusals bring the message back to the composer with the chat's one line in the
    /// phone's words: a removed phone's "Not sent: This iPhone was removed from <Mac>…", a Mac
    /// finishing an update's "Not sent: cmux on <Mac> is finishing an update…", an older daemon's
    /// "Update cmux on <Mac> to start this chat". The message never ran.
    @Test func aStartTheMacRefusesForThisIPhoneGivesTheMessageBackInThePhonesWords() async throws {
        for refusal in Self.macRefusals {
            let answer = reply(["ok": false, "error_code": refusal.code, "error": refusal.english,
                                "data": ["reason": refusal.reason]])
            let outcome: Result<AppTabStartResult, any Error>
            do {
                outcome = .success(try LiveWorkspaceCreationBackend.appTabStartResult(answer, cwd: "/Users/me/app", bound: nil,
                                                                                      mac: "MacBook Pro"))
            } catch {
                outcome = .failure(error)
            }
            let mac = Mac([outcome])
            let source = source(mac)
            let (store, task) = store(source)
            defer { task.cancel() }
            source.send(prompt("hello", "p1"))
            try await waitUntil { store.returnedDraft != nil }
            #expect(store.returnedDraft?.text == "hello", "\(refusal.reason)")
            #expect(store.turns.isEmpty, "\(refusal.reason): the message never ran")
            let expected = refusal.reason == "daemon.outdated"
                ? AgentStartCopy.update("MacBook Pro")
                : Self.said(refusal.reason, mac: "MacBook Pro").map(AgentStartCopy.failed)
            #expect(expected != nil, "\(refusal.reason)")
            #expect(store.clientError == expected, "\(refusal.reason)")
            #expect(store.clientError?.contains(refusal.english) == false, "\(refusal.reason)")
            #expect(mac.starts == 1)
        }
    }

    /// The Mac refuses the phone's Trust Folder because it refuses this iPhone's agent chats
    /// (acpmux's `device.revoked` once the person removed the phone): the message comes back in the
    /// phone's words naming the chat's Mac, never the Mac's English, and nothing is trusted.
    @Test func aTrustAnswerTheMacRefusesForThisIPhoneIsNeverTheMacsEnglish() async throws {
        for refusal in Self.macRefusals {
            let mac = Mac([.success(.untrusted(cwd: "/Users/me/app"))])
            mac.trustRefusal = AcpmuxConnection.RPCError(code: -32003, message: refusal.english, reason: refusal.reason)
            let source = StartOnSendAgentSource(summary: SessionSink.summaryValue, macName: "MacBook Pro", supported: true,
                                                hooks: mac.trustingHooks())
            let (store, task) = store(source)
            defer { task.cancel() }
            source.send(prompt("hello", "p1"))
            try await waitUntil { store.pendingPermission != nil }
            let ask = try #require(store.pendingPermission?.request)
            store.respond(to: ask, option: ask.options.first)
            try await waitUntil { store.returnedDraft != nil }
            #expect(store.returnedDraft?.text == "hello", "\(refusal.reason)")
            let said = try #require(AgentStartCopy.refusal(refusal.reason, mac: "MacBook Pro"))
            #expect(store.clientError == AgentStartCopy.failed(said), "\(refusal.reason)")
            #expect(store.clientError?.contains(refusal.english) == false, "\(refusal.reason)")
            #expect(mac.trusted.isEmpty)
            #expect(mac.starts == 1)
        }
    }

    /// Review of #75803 at e4e25d8b: Trust Folder that wasn't recorded (refused, or the line coming
    /// back) left the folder answered, and every later message came back "isn't trusted" with no
    /// question. The next message asks again, and Trust Folder then starts the chat.
    @Test func aTrustFolderNotRecordedAsksAgainOnTheNextMessage() async throws {
        let mac = Mac([.success(.untrusted(cwd: "/Users/me/app")), .success(.untrusted(cwd: "/Users/me/app")),
                       .success(.bound(session: "sess-9"))])
        mac.trustRefusal = Refused()
        let source = StartOnSendAgentSource(summary: SessionSink.summaryValue, macName: "MacBook Pro", supported: true,
                                            hooks: mac.trustingHooks())
        let (store, task) = store(source)
        defer { task.cancel() }
        source.send(prompt("hello", "p1"))
        try await waitUntil { store.pendingPermission != nil }
        let first = try #require(store.pendingPermission?.request)
        store.respond(to: first, option: first.options.first)
        try await waitUntil { store.returnedDraft != nil }
        #expect(mac.trusted.isEmpty)
        mac.trustRefusal = nil
        source.send(prompt("hello again", "p2"))
        try await waitUntil { store.pendingPermission != nil && store.pendingPermission?.request.id != first.id }
        let again = try #require(store.pendingPermission?.request, "asked again, not given back")
        #expect(again.heading == AgentStartCopy.trustTitle)
        store.respond(to: again, option: again.options.first)
        try await waitUntil { mac.sink.promptIDs == ["p2"] }
        #expect(mac.trusted == ["/Users/me/app"])
        #expect(mac.starts == 3)
    }

    /// The two together (T45 over #75803): Trust Folder the Mac keeps to itself (`trust.remote`,
    /// this phone's Full access off there) says it wasn't recorded, and leaves the folder
    /// unanswered. Once Full access is back on, the next message asks again, and Trust Folder
    /// records it (with the home confirmation as said) and starts the chat.
    @Test func aTrustAnswerTheMacKeptToItselfAsksAgainOnceItTakesIt() async throws {
        let mac = Mac([.success(.untrusted(cwd: "/Users/me/app")), .success(.untrusted(cwd: "/Users/me/app")),
                       .success(.bound(session: "sess-10"))])
        mac.trustRefusal = Self.trustKeptOnMac
        let source = StartOnSendAgentSource(summary: SessionSink.summaryValue, macName: "MacBook Pro", supported: true,
                                            hooks: mac.trustingHooks())
        let (store, task) = store(source)
        defer { task.cancel() }
        source.send(prompt("hello", "p1"))
        try await waitUntil { store.pendingPermission != nil }
        let first = try #require(store.pendingPermission?.request)
        store.respond(to: first, option: first.options.first)
        try await waitUntil { store.returnedDraft != nil }
        #expect(store.clientError == AgentStartCopy.failed(AgentStartCopy.trustNotRecorded("MacBook Pro")))
        #expect(mac.trusted.isEmpty)
        mac.trustRefusal = nil
        source.send(prompt("hello again", "p2"))
        try await waitUntil { store.pendingPermission != nil && store.pendingPermission?.request.id != first.id }
        let again = try #require(store.pendingPermission?.request, "asked again, not given back")
        #expect(again.heading == AgentStartCopy.trustTitle)
        store.respond(to: again, option: again.options.first)
        try await waitUntil { mac.sink.promptIDs == ["p2"] }
        #expect(mac.trusted == ["/Users/me/app"])
        #expect(mac.trustHomeConfirmations == [false])
        #expect(mac.starts == 3)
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
    }

    /// T45 review of #75803: the home folder, after Use Home Folder, refused for its trust: Trust
    /// Folder says the person chose the home folder (the Mac trusts it only then), as the start did.
    @Test func trustFolderAfterUseHomeSaysTheHomeFolderWasChosen() async throws {
        let mac = Mac([.success(.homeUnconfirmed(cwd: "/Users/me")), .success(.untrusted(cwd: "/Users/me")),
                       .success(.bound(session: "sess-4"))])
        let source = StartOnSendAgentSource(summary: SessionSink.summaryValue, macName: "MacBook Pro", supported: true,
                                            hooks: mac.trustingHooks())
        let (store, task) = store(source)
        defer { task.cancel() }
        source.send(prompt("hello", "p1"))
        try await waitUntil { store.pendingPermission?.request.heading == AgentStartCopy.homeTitle }
        let home = try #require(store.pendingPermission?.request)
        store.respond(to: home, option: home.options.first)
        try await waitUntil { store.pendingPermission?.request.heading == AgentStartCopy.trustTitle }
        let trust = try #require(store.pendingPermission?.request)
        store.respond(to: trust, option: trust.options.first)
        try await waitUntil { mac.sink.promptIDs == ["p1"] }
        #expect(mac.trusted == ["/Users/me"])
        #expect(mac.trustHomeConfirmations == [true])
        #expect(mac.homeConfirmations == [false, true, true])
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

    /// I51: an older Mac shows nothing when the chat opens (no "hasn't started" notice); the
    /// message comes back after Send with the chat's one line.
    @Test func anOlderMacSaysNothingUntilSendThenGivesTheDraftBack() async throws {
        let mac = Mac([])
        let source = source(mac, supported: false)
        let (store, task) = store(source)
        defer { task.cancel() }
        try await Task.sleep(for: .milliseconds(200)) // test: a window for a notice before a Send, which must not come; load only shortens it
        #expect(store.clientError == nil, "nothing before a Send")
        #expect(!store.hasTurns)
        source.send(prompt("hi", "p1"))
        try await waitUntil { store.returnedDraft != nil }
        #expect(store.returnedDraft?.text == "hi")
        #expect(store.clientError == AgentStartCopy.update("MacBook Pro"))
        #expect(!store.hasTurns, "the message never ran")
        #expect(mac.starts == 0)
    }

    /// A later reader of an older Mac's chat (the chat reopened) sees nothing either.
    @Test func anOlderMacsReopenedChatSaysNothing() async throws {
        let mac = Mac([])
        let source = source(mac, supported: false)
        let (first, task) = store(source)
        defer { task.cancel() }
        try await Task.sleep(for: .milliseconds(100)) // test: spaces the reopen after the first reader; at any spacing neither shows a notice
        let reopened = AgentChatStore(source: source)
        try await Task.sleep(for: .milliseconds(200)) // test: a window for a notice, which must not come; load only shortens it
        #expect(first.clientError == nil)
        #expect(reopened.clientError == nil)
    }

    @Test func anUnsupportedAnswerGivesTheMessageBack() async throws {
        let mac = Mac([.success(.unsupported)])
        let source = source(mac)
        let (store, task) = store(source)
        defer { task.cancel() }
        source.send(prompt("hi", "p1"))
        try await waitUntil { store.returnedDraft != nil }
        #expect(store.clientError == AgentStartCopy.update("MacBook Pro"))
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
        try await Task.sleep(for: .milliseconds(50)) // test: a window for a send to the late session, which must not come; load only shortens it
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

    @Test func anyAbsoluteFolderIsAChatFolderButNotOneThatClimbs() {
        #expect(LiveWorkspaceCreationBackend.absoluteFolder("/Users/me/x") == "/Users/me/x")
        #expect(LiveWorkspaceCreationBackend.absoluteFolder("~/x") == nil)
        #expect(LiveWorkspaceCreationBackend.absoluteFolder("/Users/me/../x") == nil)
    }
}
