import CmuxMobileTerminal
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// Tim, 2026-12: a Codex lane on the phone accepted a message, then printed "[Detached: network]"
/// and refused every key while the session kept running on the Mac. Every `detached` the daemon
/// sent ended the phone's session for good (`ended = true`: no reattach, an exit reported, typed
/// keys expired into refusal). The daemon's reasons (cmux-terminal-sizing `detach_reason`) all
/// leave the terminal running; now the phone attaches again, keeps what was typed, and only the
/// Mac's `resolve-terminal` answer ends a terminal. These tests fail on the old session.
///
/// Aziz, 2026-12-17: the phone never writes into the terminal; it shows only what the Mac's
/// terminal shows. Every state here (reconnecting, disconnected, exited, closed) is said in the
/// page's top toast, so each test also checks that every byte the page drew came from the Mac.
@MainActor @Suite struct DaemonTerminalDetachTests {
    // MARK: The decision per reason

    @Test func eachDaemonReasonHasItsDisposition() {
        typealias D = DaemonTerminalDetach
        #expect(D.classify(reason: "network", by: nil, canAskWhere: true) == .reattach)
        #expect(D.classify(reason: "network", by: nil, canAskWhere: false) == .reattach)
        #expect(D.classify(reason: "host-shutdown", by: nil, canAskWhere: true) == .reattach)
        #expect(D.classify(reason: "host-shutdown", by: nil, canAskWhere: false) == .reattach)
        #expect(D.classify(reason: "disconnected-by", by: "Tim's iPad", canAskWhere: true)
            == .heldForPerson(message: "Disconnected by Tim's iPad"))
        #expect(D.classify(reason: "disconnected-by", by: nil, canAskWhere: true)
            == .heldForPerson(message: "Disconnected from this terminal"))
        #expect(D.classify(reason: "superseded", by: nil, canAskWhere: true)
            == .heldForPerson(message: D.supersededMessage))
        // No reason: the stream ended. The Mac decides when it can be asked; otherwise it is the end.
        #expect(D.classify(reason: nil, by: nil, canAskWhere: true) == .reattach)
        #expect(D.classify(reason: nil, by: nil, canAskWhere: false) == .ended)
        // A reason a newer daemon adds is treated as a stream end, never as a kick.
        #expect(D.classify(reason: "something-new", by: nil, canAskWhere: true) == .reattach)
    }

    @Test func theParserKeepsWhoDisconnected() {
        var parser = DaemonTerminalEventParser(surface: 7)
        let line = FakeTerminalDaemon.line(["event": "detached", "surface": 7, "reason": "disconnected-by",
                                            "by": ["display_name": "Tim", "device_name": "Tim's iPad"]])
        #expect(parser.parse(line) == [.detached(reason: "disconnected-by", by: "Tim's iPad")])
        let named = FakeTerminalDaemon.line(["event": "detached", "surface": 7, "reason": "disconnected-by",
                                             "by": ["display_name": "Tim"]])
        #expect(parser.parse(named) == [.detached(reason: "disconnected-by", by: "Tim")])
        #expect(parser.parse(FakeTerminalDaemon.line(["event": "detached", "surface": 7]))
            == [.detached(reason: nil, by: nil)])
    }

    // MARK: A rig

    /// A session on a fake Mac that knows the terminal `term_1` on surface 7, with a record of
    /// what the page was told.
    @MainActor final class Rig {
        let daemon = FakeTerminalDaemon()
        let opens = DaemonTerminalRetryTests.Opens()
        let gate = Gate()
        let session: DaemonTerminalSession
        var events: [TerminalSessionEvent] = []

        init(terminalID: String? = "term_1") {
            let daemon = daemon, opens = opens, gate = gate
            daemon.terminals = ["term_1": 7]
            let link = MockMacLink { service, line in daemon.respond(service, line) }
            session = DaemonTerminalSession.patient(surface: 7, terminalID: terminalID) {
                _ = opens.next()
                try await gate.pass()
                return DaemonClient(channel: try await link.openChannel(service: "daemon", args: [:]))
            }
            session.macName = "Studio"
        }

        func start() async throws {
            session.start { [weak self] in self?.events.append($0) }
            try await waitUntil("the first attach") { session.isAttached }
        }

        var attaches: Int { daemon.recorded.filter { $0["cmd"] as? String == "attach-surface" }.count }
        var text: String {
            events.compactMap { if case .output(let data) = $0 { String(decoding: data, as: UTF8.self) } else { nil } }.joined()
        }
        var exited: Bool { events.contains { if case .exited = $0 { true } else { false } } }
        var states: [TerminalConnectionState] {
            events.compactMap { if case .connection(let state) = $0 { state } else { nil } }
        }

        /// Every `.output` the page got is the Mac's bytes or the mirror's reset (`ESC c`, which
        /// draws nothing): the phone wrote no text of its own.
        var onlyMacOutput: Bool {
            var rest = text
            for mac in [daemon.replay, daemon.afterAttach ?? "", "\u{1B}c"] where !mac.isEmpty {
                rest = rest.replacingOccurrences(of: mac, with: "")
            }
            return rest.isEmpty
        }

        func detach(_ reason: String?, by: [String: Any]? = nil) {
            var line: [String: Any] = ["event": "detached", "surface": session.surface]
            if let reason { line["reason"] = reason }
            if let by { line["by"] = by }
            session.handle(FakeTerminalDaemon.line(line))
        }
    }

    /// Holds new channels shut while `held`, as a Mac still restarting its daemon.
    final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var isHeld = false
        var held: Bool {
            get { lock.withLock { isHeld } }
            set { lock.withLock { isHeld = newValue } }
        }
        func pass() async throws {
            while held { try await Task.sleep(for: .milliseconds(5)) } // test: a gate the test opens, polled
        }
    }

    // MARK: Reattach on every reason that leaves the terminal running

    @Test(.timeLimit(.minutes(1)), arguments: ["network", "host-shutdown", nil, "something-new"] as [String?])
    func aDetachedTerminalThatLivesOnAttachesAgain(reason: String?) async throws {
        let rig = Rig()
        defer { rig.session.stop() }
        try await rig.start()
        rig.detach(reason)
        #expect(!rig.session.isAttached, "the detached channel is not this view's any more")
        #expect(rig.states.last == .reattaching(mac: "Studio"), "the page says Reconnecting, not Detached: \(rig.states)")
        try await waitUntil("the reattach") { rig.attaches == 2 && rig.session.isAttached }
        #expect(!rig.exited, "a detach of a running terminal reported an exit")
        #expect(rig.onlyMacOutput, "the phone wrote into the terminal: \(rig.text)")
        #expect(rig.daemon.recorded.contains { $0["cmd"] as? String == "resolve-terminal" },
                "the reattach asked the Mac where the terminal is")
        #expect(rig.states.last == .attached)
    }

    /// The Mac restarted its daemon (`host-shutdown`, an update): it is gone for a while, then
    /// numbers its surfaces again. The phone keeps "Reconnecting…", follows the terminal by its id
    /// and attaches there.
    @Test(.timeLimit(.minutes(1))) func aDaemonRestartIsFollowedToTheTerminalsNewSurface() async throws {
        let rig = Rig()
        defer { rig.session.stop() }
        try await rig.start()
        rig.gate.held = true
        rig.detach("host-shutdown")
        try await waitUntil("the reattach to wait on the restarting Mac") { rig.opens.count >= 2 }
        #expect(rig.session.connectionState == .reattaching(mac: "Studio"))
        rig.daemon.terminals = ["term_1": 9]
        rig.daemon.liveSurface = 9
        rig.gate.held = false
        try await waitUntil("the reattach on the new surface") { rig.session.isAttached }
        #expect(rig.session.surface == 9)
        #expect(!rig.exited)
    }

    // MARK: What was typed meanwhile

    @Test(.timeLimit(.minutes(1))) func keysTypedWhileDetachedAreSentAfterTheReattach() async throws {
        let rig = Rig()
        defer { rig.session.stop() }
        try await rig.start()
        rig.gate.held = true
        rig.detach("network")
        rig.session.send(Data("echo hi\r".utf8))
        #expect(!rig.daemon.recorded.contains { $0["cmd"] as? String == "send" }, "nothing to send it on yet")
        rig.gate.held = false
        try await waitUntil("the typed keys") { rig.daemon.recorded.contains { $0["cmd"] as? String == "send" } }
        let send = try #require(rig.daemon.recorded.first { $0["cmd"] as? String == "send" })
        #expect(send["bytes"] as? String == Data("echo hi\r".utf8).base64EncodedString())
        #expect(!rig.events.contains { if case .inputNotSent = $0 { true } else { false } }, "the keys were dropped")
        let order = rig.daemon.recorded.compactMap { $0["cmd"] as? String }
        #expect(order.lastIndex(of: "attach-surface")! < order.firstIndex(of: "send")!, "sent on the new attach")
    }

    /// The composer's Send (Tim's Codex lane): queued while detached, sent once attached again.
    @Test(.timeLimit(.minutes(1))) func aComposerSendWhileDetachedIsSentAfterTheReattach() async throws {
        let rig = Rig()
        rig.daemon.pasteSubmit = true
        defer { rig.session.stop() }
        try await rig.start()
        rig.gate.held = true
        rig.detach("network")
        var notSent = false
        #expect(rig.session.sendPasteAndSubmit("fix the tests") { notSent = true })
        rig.gate.held = false
        try await waitUntil("the composer's send") {
            rig.daemon.recorded.contains { $0["cmd"] as? String == "send" && $0["submit"] != nil }
        }
        #expect(!notSent, "the composer's draft was handed back")
    }

    /// The terminal turns out to have exited while a composer send waited for it: the send is
    /// handed back ("not sent"), so the composer gets the message back instead of losing it.
    @Test(.timeLimit(.minutes(1))) func aComposerSendWaitingForATerminalThatExitedIsHandedBack() async throws {
        let rig = Rig()
        rig.daemon.pasteSubmit = true
        defer { rig.session.stop() }
        try await rig.start()
        rig.gate.held = true
        rig.daemon.exited = ["term_1"]
        rig.detach(nil)
        var notSent = false
        #expect(rig.session.sendPasteAndSubmit("fix the tests") { notSent = true })
        rig.gate.held = false
        try await waitUntil("the exit") { rig.exited }
        #expect(notSent, "the composer's message was dropped without a word")
        let inputNotSentAt = rig.events.firstIndex { if case .inputNotSent(let bytes) = $0 { bytes > 0 } else { false } }
        let attachedAt = rig.events.lastIndex(of: .connection(.attached))
        #expect(inputNotSentAt != nil && attachedAt != nil && inputNotSentAt! < attachedAt!,
                "said while the page still knows the send was held: \(rig.events)")
        #expect(!rig.daemon.recorded.contains { $0["cmd"] as? String == "send" })
    }

    // MARK: Disconnected on purpose: no fight

    @Test(.timeLimit(.minutes(1)), arguments: ["disconnected-by", "superseded"])
    func aViewDisconnectedOnPurposeWaitsForThePerson(reason: String) async throws {
        let rig = Rig()
        defer { rig.session.stop() }
        try await rig.start()
        rig.detach(reason, by: ["device_name": "Tim's iPad"])
        let line = reason == "disconnected-by" ? "Disconnected by Tim's iPad" : DaemonTerminalDetach.supersededMessage
        #expect(rig.session.connectionState == .disconnected(line: line))
        #expect(rig.states.last == .disconnected(line: line), "the page's toast was told: \(rig.states)")
        #expect(!rig.exited)
        #expect(rig.onlyMacOutput, "the phone wrote into the terminal: \(rig.text)")
        // Neither the session nor a new link (app wake, transport switch) takes it back.
        rig.session.reconnect()
        try await Task.sleep(for: .milliseconds(300)) // test: a window for an attach that must not come; load only shortens it
        #expect(rig.attaches == 1, "the phone took the view back by itself: two clients would fight")
        #expect(rig.opens.count == 1)
        // The person's Retry does.
        rig.session.retryNow()
        try await waitUntil("Retry's attach") { rig.session.isAttached }
        #expect(rig.attaches == 2)
        #expect(rig.session.connectionState == .attached)
    }

    @Test(.timeLimit(.minutes(1))) func typingIntoADisconnectedViewTakesItBackAndSendsTheKeys() async throws {
        let rig = Rig()
        defer { rig.session.stop() }
        try await rig.start()
        rig.detach("disconnected-by", by: ["display_name": "Aziz"])
        rig.session.send(Data("y".utf8))
        try await waitUntil("the key") { rig.daemon.recorded.contains { $0["cmd"] as? String == "send" } }
        #expect(rig.attaches == 2)
        #expect(rig.session.isAttached)
    }

    /// A Mac that detaches every attach at once (another client taking it back each time, a
    /// daemon bug) is retried on the backoff and then left to Retry: never a loop. The bound is the
    /// session's quick-drop count (one at once, then one per backoff delay).
    @Test(.timeLimit(.minutes(1))) func aMacThatDetachesEveryAttachIsNotALoop() async throws {
        let rig = Rig()
        rig.session.reattachBackoff = [0.01, 0.01]
        defer { rig.session.stop() }
        try await rig.start()
        for attach in 2...4 {
            rig.detach("network")
            try await waitUntil("attach \(attach)") { rig.attaches == attach && rig.session.isAttached }
        }
        rig.detach("network")
        guard case .failed = rig.session.connectionState else {
            Issue.record("still reattaching: \(rig.session.connectionState)")
            return
        }
        try await Task.sleep(for: .milliseconds(300)) // test: a window for an attach that must not come; load only shortens it
        #expect(rig.attaches == 4)
        // Retry still works.
        rig.session.retryNow()
        try await waitUntil("Retry's attach") { rig.session.isAttached }
    }

    // MARK: A real end

    /// A stream that ended because the terminal's process exited: the reattach asks the Mac, which
    /// says so, and the page shows the exit, not "Reconnecting…" for ever.
    @Test(.timeLimit(.minutes(1))) func aTerminalThatExitedEndsWithItsExitLine() async throws {
        let rig = Rig()
        defer { rig.session.stop() }
        try await rig.start()
        rig.daemon.exited = ["term_1"]
        rig.detach(nil)
        try await waitUntil("the exit") { rig.exited }
        #expect(rig.onlyMacOutput, "the exit was written into the terminal: \(rig.text)")
        #expect(rig.attaches == 1, "an exited terminal is not attached again")
    }

    /// No id to ask the Mac by: a stream end is the end, said to the page as an event.
    @Test func aStreamEndWithNoIdEndsTheTerminal() async throws {
        let rig = Rig(terminalID: nil)
        defer { rig.session.stop() }
        try await rig.start()
        rig.detach(nil)
        #expect(rig.events.contains(.closedOnMac))
        #expect(!rig.exited, "a closed terminal is not said to have exited")
        #expect(rig.onlyMacOutput, "the end was written into the terminal: \(rig.text)")
    }

    // MARK: The app wakes

    /// Detached while the link went down too (the app was suspended): the self-reattach finds no
    /// link and waits; the new link on wake reattaches it.
    @Test(.timeLimit(.minutes(1))) func aDetachDuringSuspendReattachesWhenTheLinkComesBack() async throws {
        let daemon = FakeTerminalDaemon()
        daemon.terminals = ["term_1": 7]
        let live = MockMacLink { service, line in daemon.respond(service, line) }
        let down = LinkFlag()
        let session = DaemonTerminalSession.patient(surface: 7, terminalID: "term_1") {
            if down.on { throw LinkError(code: "no-link", message: "Not connected to the Mac") }
            return DaemonClient(channel: try await live.openChannel(service: "daemon", args: [:]))
        }
        defer { session.stop() }
        var exited = false
        session.start { if case .exited = $0 { exited = true } }
        try await waitUntil { session.isAttached }
        down.on = true
        session.handle(FakeTerminalDaemon.line(["event": "detached", "surface": 7, "reason": "network"]))
        try await waitUntil("the self-reattach to find no link") { !session.isAttaching && session.connectionState == .reattaching(mac: nil) }
        down.on = false
        session.reconnect()
        try await waitUntil("the reattach on the new link") { session.isAttached }
        #expect(!exited)
    }

    final class LinkFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var on: Bool {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }
}

#if DEBUG
/// The mock Mac's detach command (`-cmux-mobile-mock-mac-detach on`), which the UI proof runs on.
@MainActor @Suite struct MockMacDetachScriptTests {
    @Test func theCommandParses() {
        typealias Step = MockMacTerminals.DetachStep
        #expect(Step.parse("!detach network+7\r") == Step(reason: "network", by: nil, hold: 7))
        #expect(Step.parse("!detach disconnected-by@Tim's iPad") == Step(reason: "disconnected-by", by: "Tim's iPad", hold: 0))
        #expect(Step.parse("!detach none") == Step(reason: "none", by: nil, hold: 0))
        #expect(Step.parse("echo hi\r") == nil)
        #expect(Step.parse("!detach \r") == nil)
    }
}
#endif
