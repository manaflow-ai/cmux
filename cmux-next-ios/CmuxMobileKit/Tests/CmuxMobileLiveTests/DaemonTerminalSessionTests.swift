import CmuxMobileTerminal
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// A cmux-tui daemon stand-in for one PTY surface: answers `identify`,
/// `attach-surface` (vt-state replay first, then the reply), `send` and
/// `resize-surface`, and records every command.
final class FakeTerminalDaemon: @unchecked Sendable {
    private let lock = NSLock()
    private var commands: [[String: Any]] = []
    /// The next N attaches answer "unknown surface" (a Mac host that just restarted).
    var failNextAttaches = 0
    /// `identify` advertises attach-initial-size.
    var initialSize = false
    /// `identify` advertises size-lease-v1.
    var sizeLease = false
    /// `identify` advertises shared-sizing-v1: the attach reply carries the
    /// view's participant and size state, and a newer `size-state` follows.
    var sharedSizing = false
    /// The owners of the size state the attach sends (shared sizing).
    var owners = ["c2"]
    /// The Mac's sizing policy (`get-host-size-policy`, `set-host-size-policy`).
    var hostPolicy: [String: Any] = ["mode": "smallest", "order": [String]()]
    /// The surface the terminal is on now (a daemon restart renumbers it).
    var liveSurface = 7
    /// `resolve-terminal` answers: terminal id to its surface (nil: the
    /// daemon does not know the command).
    var terminals: [String: Int]? = nil
    /// `resolve-terminal {tab}` answers (`terminal-by-tab-v1`): `tab_resource_id` to the tab's
    /// surface (nil: the daemon does not know the field).
    var tabs: [String: Int]? = nil
    /// The next N `resolve-terminal` answers have a null surface (restoring).
    var restoring = 0
    /// Terminals whose process exited while no surface shows them:
    /// `resolve-terminal` answers a null surface with lifecycle `exited`.
    var exited: Set<String> = []
    /// The next N `resolve-terminal` answers are terminal_not_found (a registry
    /// still loading right after the Mac app restarted).
    var missing = 0
    /// The `vt-state` replay an attach sends.
    var replay = "hello\r\n$ "
    /// Live output right after the attach reply (nil: none).
    var afterAttach: String? = "\u{1B}[?1049hTUI"
    /// `send` is recorded but never answered (its reply lost on the way).
    var unansweredSends = false
    /// `resize-surface` is recorded but never answered (its reply stuck
    /// behind the terminal's output on a slow link).
    var unansweredResizes = false
    /// `identify` advertises size-lease-v2 (the 8 s lease).
    var shortSizeLease = false
    /// `identify` advertises attach-replay-history-rows-v1: an attach with
    /// `replay_history_rows` gets a replay of the screen and that many of
    /// the newest of `historyRows` rows, and `history_rows_omitted`.
    var tailReplay = false
    /// The Mac terminal's history rows above its screen (tail replays).
    var historyRows = 0
    /// The lane refuses `replay_history_rows` (a Mac app older than its daemon).
    var laneRefusesHistoryRows = false
    /// A daemon that knows the hybrid stream (`agent-cli-hybrid-v1`): an attach of a
    /// connection that declared it gets these events after its reply instead of `afterAttach`
    /// (empty: the daemon is older than the hybrid stream and ignores the capability).
    var hybridEvents: [[String: Any]] = []
    /// `identify` lists agent-cli-hybrid-v1 and v2.
    var advertisesHybrid = false
    /// `identify` lists send-key-v1 (`send` takes `key`).
    var sendKeys = false
    /// `identify` lists send-expect-agent-v1 (`send` takes `submit` with `paste`).
    var pasteSubmit = false
    /// `send` with `submit` is answered with an error (a daemon refusing the paste).
    var refusesPasteSubmit = false
    private var declaredHybrid = false

    var recorded: [[String: Any]] { lock.withLock { commands } }

    func respond(_ service: String, _ data: Data) -> [Data] {
        // A batch (`DaemonClient.requests`) is several lines in one write.
        data.split(separator: 0x0A).flatMap { respondLine(service, Data($0)) }
    }

    private func respondLine(_ service: String, _ line: Data) -> [Data] {
        guard service == "daemon", let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let id = object["id"] as? String, let cmd = object["cmd"] as? String else { return [] }
        lock.withLock { commands.append(object) }
        func reply(_ data: [String: Any] = [:]) -> Data {
            Self.line(["id": id, "ok": true, "data": data])
        }
        switch cmd {
        case "set-client-info":
            let declared = (object["capabilities"] as? [String] ?? []).contains("agent-cli-hybrid-v1")
            lock.withLock { declaredHybrid = declared }
            return [reply()]
        case "send" where lock.withLock({ unansweredSends }):
            return []
        case "send" where object["submit"] != nil && lock.withLock({ refusesPasteSubmit }):
            return [Self.line(["id": id, "ok": false, "error": "send refused"])]
        case "resize-surface" where lock.withLock({ unansweredResizes }):
            return []
        case "identify" where initialSize || sizeLease || shortSizeLease || sharedSizing || tailReplay || sendKeys || pasteSubmit || lock.withLock({ advertisesHybrid }):
            // Built in steps: one long `+` chain is too slow for the type checker.
            var capabilities: [String] = []
            if initialSize { capabilities.append("attach-initial-size") }
            if sizeLease { capabilities.append("size-lease-v1") }
            if shortSizeLease { capabilities.append("size-lease-v2") }
            if lock.withLock({ advertisesHybrid }) { capabilities += ["agent-cli-hybrid-v1", "agent-cli-hybrid-v2"] }
            if sharedSizing { capabilities += ["shared-sizing-v1", "host-size-policy-v1"] }
            if tailReplay { capabilities.append("attach-replay-history-rows-v1") }
            if sendKeys { capabilities.append("send-key-v1") }
            if pasteSubmit { capabilities.append("send-expect-agent-v1") }
            return [reply(["capabilities": capabilities])]
        case "attach-surface" where object["replay_history_rows"] != nil && lock.withLock({ laneRefusesHistoryRows }):
            return [Self.line(["id": id, "ok": false, "error": "attach-surface does not take replay_history_rows from a phone"])]
        case "get-host-size-policy":
            return [reply(["policy": lock.withLock { hostPolicy }, "mac_participants": object["surface"] == nil ? [String]() : ["c1"]])]
        case "set-host-size-policy":
            guard var policy = object["policy"] as? [String: Any] else {
                return [Self.line(["id": id, "ok": false, "error": "bad request: policy"])]
            }
            lock.withLock {
                if policy["order"] == nil { policy["order"] = hostPolicy["order"] }
                hostPolicy = policy
            }
            return [reply(["policy": policy])]
        case "resolve-terminal" where object["tab"] != nil:
            guard let tabs = lock.withLock({ self.tabs }) else {
                return [Self.line(["id": id, "ok": false, "error": "bad request: missing field `terminal_id`"])]
            }
            guard let tab = object["tab"] as? String, let surface = tabs[tab] else {
                return [Self.line(["id": id, "ok": false, "error": "terminal_not_found"])]
            }
            return [reply(["surface": surface, "tab": tab, "tabs": [tab], "terminal_id": NSNull()])]
        case "resolve-terminal":
            guard let terminals = lock.withLock({ self.terminals }) else {
                return [Self.line(["id": id, "ok": false, "error": "unknown command resolve-terminal"])]
            }
            let restoringNow: Bool = lock.withLock {
                guard restoring > 0 else { return false }
                restoring -= 1
                return true
            }
            if restoringNow { return [reply(["surface": NSNull(), "terminal_id": object["terminal_id"] ?? ""])] }
            if let terminal = object["terminal_id"] as? String, lock.withLock({ exited.contains(terminal) }) {
                return [reply(["surface": NSNull(), "terminal_id": terminal, "lifecycle": "exited"])]
            }
            let missingNow: Bool = lock.withLock {
                guard missing > 0 else { return false }
                missing -= 1
                return true
            }
            if missingNow { return [Self.line(["id": id, "ok": false, "error": "terminal_not_found"])] }
            guard let id2 = object["terminal_id"] as? String, let surface = terminals[id2] else {
                return [Self.line(["id": id, "ok": false, "error": "terminal_not_found"])]
            }
            return [reply(["surface": surface, "terminal_id": id2])]
        case "attach-surface":
            let fail: Bool = lock.withLock {
                guard failNextAttaches > 0 else { return false }
                failNextAttaches -= 1
                return true
            }
            if fail {
                // The replay a refusing daemon never sends; a stray event first, then the refusal.
                return [Self.line(["event": "output", "surface": 7, "data": Data("stale".utf8).base64EncodedString()]),
                        Self.line(["id": id, "ok": false, "error": "unknown surface 7"])]
            }
            let live = lock.withLock { liveSurface }
            guard object["surface"] as? Int == live else {
                return [Self.line(["id": id, "ok": false, "error": "unknown surface \(object["surface"] as? Int ?? -1)"])]
            }
            let (shared, owners) = lock.withLock { (sharedSizing, self.owners) }
            func sizeState(_ generation: Int) -> [String: Any] {
                ["generation": generation, "cols": 80, "rows": 24, "reason": "smallest", "owners": owners,
                 "policy": ["mode": "smallest", "priority": [], "fixed": NSNull()],
                 "participants": [["id": "c1", "device_kind": "mac", "viewport": ["cols": 80, "rows": 24], "counts": true],
                                  ["id": "c2", "device_kind": "iphone", "device_id": "ios-1", "viewport": ["cols": 80, "rows": 30], "counts": true]]]
            }
            var state: [String: Any] = ["event": "vt-state", "surface": live, "cols": 80, "rows": 24,
                                        "data": Data(replay.utf8).base64EncodedString()]
            if let allowance = object["replay_history_rows"] as? Int, lock.withLock({ tailReplay }) {
                let history = lock.withLock { historyRows }
                let kept = min(history, allowance)
                state["history_rows_omitted"] = history - kept
                state["data"] = Data("[\(kept) rows]\(replay)".utf8).base64EncodedString()
            }
            let lines: [Data] = [
                Self.line(state),
                reply(shared ? ["lease": "l1", "participant": "c2", "size_state": sizeState(1)] as [String: Any] : ["lease": "l1"]),
            ] + (shared ? [Self.line(["event": "size-state", "surface": live, "self_participant": "c2", "state": sizeState(2)])] : [])
            let hybrid: [[String: Any]] = lock.withLock { declaredHybrid ? hybridEvents : [] }
            if !hybrid.isEmpty {
                return lines + hybrid.map { event in
                    var event = event
                    event["surface"] = live
                    return Self.line(event)
                }
            }
            return lines
                + (afterAttach.map { [Self.line(["event": "output", "surface": live, "data": Data($0.utf8).base64EncodedString()])] } ?? []) + [
                Self.line(["event": "output", "surface": 8, "data": Data("other".utf8).base64EncodedString()]),
            ]
        default:
            return [reply()]
        }
    }

    static func line(_ object: [String: Any]) -> Data {
        var data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        data.append(0x0A)
        return data
    }
}

@MainActor @Suite struct DaemonTerminalSessionTests {
    @Test(arguments: [false, true])
    func failedAttachKeepsRecoveryVisibleAndRetryCallsTheLoader(wasAttached: Bool) async throws {
        let daemon = FakeTerminalDaemon()
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        let channels = ChannelLog()
        let session = DaemonTerminalSession.patient(surface: 7) {
            DaemonClient(channel: try await channels.open(on: link))
        }
        defer { session.stop() }
        session.reattachBackoff = []
        var screenState = session.connectionState
        if !wasAttached { daemon.failNextAttaches = 1 }
        session.start { screenState = screenState.applying($0) }
        if wasAttached {
            try await waitUntil { session.isAttached }
            try await linkDrops(channels, under: session, reason: "remote closed")
            daemon.failNextAttaches = 1
            channels.restoreLink()
            session.reconnect()
        }
        try await waitUntil { if case .failed = screenState { true } else { false } }
        #expect(!screenState.isAttached)
        #expect(!screenState.showsProgress)
        #expect(screenState.label != nil)
        #expect(session.connectionState == screenState)
        let attempts = daemon.recorded.filter { $0["cmd"] as? String == "attach-surface" }.count
        session.reconnect()
        try await waitUntil { session.isAttached }
        #expect(screenState.isAttached)
        #expect(daemon.recorded.filter { $0["cmd"] as? String == "attach-surface" }.count == attempts + 1)
    }

    @Test func attachesReplaysAndForwardsInput() async throws {
        let daemon = FakeTerminalDaemon()
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        let session = DaemonTerminalSession.patient(surface: 7) {
            DaemonClient(channel: try await link.openChannel(service: "daemon", args: [:]))
        }
        var events: [TerminalSessionEvent] = []
        session.start { events.append($0) }
        session.resize(columns: 54, rows: 42)
        try await waitUntil { events.contains(.alternateScreen(true)) }
        let output = events.compactMap { event -> String? in
            if case .output(let data) = event { return String(decoding: data, as: UTF8.self) }
            return nil
        }.joined()
        // A reset first (the mirror starts clean and places the Mac's screen), then the replay; surface 8 ignored.
        #expect(output == "\u{1B}chello\r\n$ \u{1B}[?1049hTUI")
        #expect(session.remoteRows == 24)
        #expect(session.isAlternateScreen)

        session.send(Data("ls\r".utf8))
        try await waitUntil { daemon.recorded.contains { $0["cmd"] as? String == "send" } }
        let send = try #require(daemon.recorded.first { $0["cmd"] as? String == "send" })
        #expect(send["surface"] as? Int == 7)
        #expect(send["bytes"] as? String == Data("ls\r".utf8).base64EncodedString())
        let resize = try #require(daemon.recorded.first { $0["cmd"] as? String == "resize-surface" })
        #expect(resize["cols"] as? Int == 54)
        #expect(resize["rows"] as? Int == 42)
        // The resize waited for the attach.
        let order = daemon.recorded.compactMap { $0["cmd"] as? String }
        #expect(order.firstIndex(of: "attach-surface")! < order.firstIndex(of: "resize-surface")!)
    }

    /// Keystrokes go on their own input-lane channel; resizes stay on the
    /// attach channel (geometry authority belongs to the attaching client).
    @Test func keystrokesRideTheInputLane() async throws {
        let main = FakeTerminalDaemon()
        let lane = FakeTerminalDaemon()
        let mainLink = MockMacLink { service, line in main.respond(service, line) }
        let laneLink = MockMacLink { service, line in lane.respond(service, line) }
        let session = DaemonTerminalSession.patient(surface: 7, open: {
            DaemonClient(channel: try await mainLink.openChannel(service: "daemon", args: [:]))
        }, openInput: {
            DaemonClient(channel: try await laneLink.openInputChannel(service: "daemon", args: [:]))
        })
        session.start { _ in }
        session.resize(columns: 80, rows: 30)
        try await waitUntil { session.isAttached }
        // The lane opens just after the attach: type a key each time the last one was answered
        // until one rides the lane.
        var typed = 0
        try await waitUntil("a send on the input lane") {
            if lane.recorded.contains(where: { $0["cmd"] as? String == "send" }) { return true }
            if session.inputsInFlight == 0, !session.inputDrainPending {
                session.send(Data("x".utf8))
                typed += 1
            }
            return false
        }
        #expect(lane.recorded.contains { $0["cmd"] as? String == "send" })
        #expect(!lane.recorded.contains { $0["cmd"] as? String == "resize-surface" })
        #expect(main.recorded.contains { $0["cmd"] as? String == "resize-surface" })
        // Every keystroke arrived exactly once, across both channels.
        let sent = (main.recorded + lane.recorded).filter { $0["cmd"] as? String == "send" }
            .compactMap { ($0["bytes"] as? String).flatMap { Data(base64Encoded: $0) } }
            .reduce(into: Data()) { $0.append($1) }
        try await waitUntil {
            (main.recorded + lane.recorded).filter { $0["cmd"] as? String == "send" }
                .compactMap { ($0["bytes"] as? String).flatMap { Data(base64Encoded: $0) }?.count }.reduce(0, +) == typed
        }
        #expect(sent.allSatisfy { $0 == UInt8(ascii: "x") })
    }

    /// TUI fast scroll: input does not wait for the last `send`'s reply.
    /// One small request at a time stalled a flick for the link's whole
    /// retransmission timeout (1 s, then 2 s) whenever a segment was lost
    /// over TURN; with the next batch already behind it, TCP repairs the loss
    /// from the duplicate ACKs within a few segments.
    @Test func inputDoesNotWaitForTheLastReply() async throws {
        let daemon = FakeTerminalDaemon()
        daemon.unansweredSends = true
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        let session = DaemonTerminalSession.patient(surface: 7) {
            DaemonClient(channel: try await link.openChannel(service: "daemon", args: [:]))
        }
        // A fixed clock keeps detached-input expiration out of this test.
        session.now = { 1000 }
        session.start { _ in }
        try await waitUntil { session.isAttached }
        let sends = { daemon.recorded.filter { $0["cmd"] as? String == "send" }
            .compactMap { ($0["bytes"] as? String).flatMap { Data(base64Encoded: $0) } } }
        session.send(Data("a".utf8))
        try await waitUntil { sends().count == 1 }
        session.send(Data("b".utf8))
        try await waitUntil { sends().count == 2 }
        session.send(Data("c".utf8))
        try await waitUntil { sends().count == 3 }
        // In order, each once.
        #expect(sends() == ["a", "b", "c"].map { Data($0.utf8) })
    }

    /// Review of the pipelined input: a `send` that was written and then
    /// lost its channel may already have been typed on the Mac. It is never
    /// sent again (a doubled Return runs a command twice), neither are the
    /// keys typed after it, and the screen is told.
    @Test func aWrittenSendIsNeverSentTwiceAfterTheChannelFails() async throws {
        let daemon = FakeTerminalDaemon()
        daemon.unansweredSends = true
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        let channels = ChannelLog()
        let session = DaemonTerminalSession.patient(surface: 7) {
            DaemonClient(channel: try await channels.open(on: link))
        }
        var events: [TerminalSessionEvent] = []
        // A fixed clock keeps detached-input expiration out of this test.
        session.now = { 1000 }
        session.start { events.append($0) }
        try await waitUntil { session.isAttached }
        let sends = { daemon.recorded.filter { $0["cmd"] as? String == "send" }.count }
        session.send(Data("ls\r".utf8))
        try await waitUntil { sends() == 1 }
        session.send(Data("pwd".utf8))
        try await waitUntil { sends() == 2 }
        try await linkDrops(channels, under: session, reason: "link dropped")
        try await waitUntil { events.contains(.inputNotSent(bytes: 6)) }
        daemon.unansweredSends = false
        channels.restoreLink()
        session.reconnect()
        try await waitUntil { session.isAttached }
        session.send(Data("x".utf8))
        try await waitUntil { sends() == 3 }
        let last = daemon.recorded.last { $0["cmd"] as? String == "send" }
        #expect(last?["bytes"] as? String == Data("x".utf8).base64EncodedString())
    }

    /// A `send` whose write failed never reached the Mac: it goes again, in
    /// order, before keys typed after it.
    @Test func aSendWhoseWriteFailedIsSentAgainInOrder() async throws {
        let daemon = FakeTerminalDaemon()
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        let gate = WriteGate()
        let channels = ChannelLog()
        let session = DaemonTerminalSession.patient(surface: 7) {
            DaemonClient(channel: GatedChannel(try await channels.open(on: link), gate: gate))
        }
        var events: [TerminalSessionEvent] = []
        session.start { events.append($0) }
        try await waitUntil { session.isAttached }
        gate.failSends = 1
        // The write fails with the link: the session's own reattach finds none, so `b` is
        // typed while it is detached.
        channels.takeLinkDown()
        session.send(Data("a".utf8))
        try await waitUntil("the session's own reattach to find no link") {
            channels.refusedOpens > 0 && !session.isAttached && !session.isAttaching
        }
        session.send(Data("b".utf8))
        channels.restoreLink()
        session.reconnect()
        try await waitUntil { session.isAttached }
        let typed = { daemon.recorded.filter { $0["cmd"] as? String == "send" }
            .compactMap { ($0["bytes"] as? String).flatMap { Data(base64Encoded: $0) } }
            .reduce(into: Data()) { $0.append($1) } }
        try await waitUntil { typed() == Data("ab".utf8) }
        #expect(!events.contains { if case .inputNotSent = $0 { true } else { false } })
    }

    /// A failed attach channel is closed, so its other unanswered sends
    /// settle and input after the reattach is not stuck behind them.
    @Test func inputIsNotStuckAfterASendFailsBehindAnUnansweredOne() async throws {
        let daemon = FakeTerminalDaemon()
        daemon.unansweredSends = true
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        let gate = WriteGate()
        let channels = ChannelLog()
        let session = DaemonTerminalSession.patient(surface: 7) {
            DaemonClient(channel: GatedChannel(try await channels.open(on: link), gate: gate))
        }
        var events: [TerminalSessionEvent] = []
        // A fixed clock keeps detached-input expiration out of this test.
        session.now = { 1000 }
        session.start { events.append($0) }
        try await waitUntil { session.isAttached }
        session.send(Data("a".utf8))
        try await waitUntil { daemon.recorded.contains { $0["cmd"] as? String == "send" } }
        gate.failSends = 1
        // The write fails with the link: the session's own reattach finds none.
        channels.takeLinkDown()
        session.send(Data("b".utf8))
        // "a" was written and is dropped with "b" (it may have been typed).
        try await waitUntil { events.contains(.inputNotSent(bytes: 2)) }
        try await waitUntil("the session's own reattach to find no link") {
            channels.refusedOpens > 0 && !session.isAttached && !session.isAttaching
        }
        daemon.unansweredSends = false
        channels.restoreLink()
        session.reconnect()
        try await waitUntil { session.isAttached }
        session.send(Data("c".utf8))
        try await waitUntil {
            daemon.recorded.last { $0["cmd"] as? String == "send" }?["bytes"] as? String == Data("c".utf8).base64EncodedString()
        }
    }

    /// TUI scroll tail: a `send` with no answer well past the link's round
    /// trip gets three `ping`s behind it on the same channel. Their segments
    /// make the receiver send duplicate ACKs (or later replies), so a lost
    /// last segment of a flick is retransmitted at once instead of after the
    /// 1 s retransmission timeout. The send itself is never repeated.
    @Test func aStalledSendIsFollowedByTailProbes() async throws {
        let daemon = FakeTerminalDaemon()
        daemon.unansweredSends = true
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        let session = DaemonTerminalSession.patient(surface: 7) {
            DaemonClient(channel: try await link.openChannel(service: "daemon", args: [:]))
        }
        session.tailProbeDelay = .milliseconds(30)
        // A fixed clock keeps detached-input expiration out of this test.
        session.now = { 1000 }
        session.start { _ in }
        try await waitUntil { session.isAttached }
        session.send(Data("a".utf8))
        let count = { (cmd: String) in daemon.recorded.filter { $0["cmd"] as? String == cmd }.count }
        try await waitUntil { count("ping") >= 3 }
        #expect(count("send") == 1)
    }

    /// An input ACK can disarm a probe while that probe's ping write is still
    /// blocked in the link. Cancelling that probe must preserve the healthy
    /// channel so the next keystroke can use it.
    @Test(.timeLimit(.minutes(3))) func anInputAckDisarmsABlockedProbeWithoutClosingTheChannel() async throws {
        let channel = ProbeCancellationChannel()
        let session = DaemonTerminalSession.patient(surface: 7) {
            DaemonClient(channel: channel)
        }
        session.tailProbeDelay = .milliseconds(20)
        session.start { _ in }
        defer {
            session.stop()
            channel.releasePing()
        }
        try await waitUntil { session.isAttached }

        session.send(Data("a".utf8))
        var started = channel.pingStarted.makeAsyncIterator()
        _ = await started.next()
        channel.releaseInputAck()
        try await waitUntil { session.inputsInFlight == 0 }
        #expect(!channel.closed)

        session.send(Data("b".utf8))
        try await waitUntil { channel.inputCount >= 2 }
        #expect(!channel.closed)
    }

    @Test func anAnsweredSendSendsNoTailProbe() async throws {
        let daemon = FakeTerminalDaemon()
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        let session = DaemonTerminalSession.patient(surface: 7) {
            DaemonClient(channel: try await link.openChannel(service: "daemon", args: [:]))
        }
        session.tailProbeDelay = .seconds(60)
        session.start { _ in }
        try await waitUntil { session.isAttached }
        session.send(Data("a".utf8))
        try await waitUntil { daemon.recorded.contains { $0["cmd"] as? String == "send" } }
        // Answered: the probe armed at the write is gone.
        try await waitUntil { session.inputsInFlight == 0 }
        #expect(!session.tailProbeArmed)
        #expect(!daemon.recorded.contains { $0["cmd"] as? String == "ping" })
    }

    /// TUI scroll tail: a lost reply must not stop input after a few frames
    /// (later sends keep the reverse direction moving, so the loss is
    /// repaired by duplicate ACKs): at least 32 sends may be unanswered.
    @Test(.timeLimit(.minutes(3))) func manyUnansweredSendsStillGoOut() async throws {
        let daemon = FakeTerminalDaemon()
        daemon.unansweredSends = true
        let (written, didWrite) = AsyncStream<Void>.makeStream()
        let link = MockMacLink { service, line in
            let replies = daemon.respond(service, line)
            for data in line.split(separator: 0x0A) {
                if let request = try? JSONSerialization.jsonObject(with: Data(data)) as? [String: Any],
                   request["cmd"] as? String == "send" { didWrite.yield(()) }
            }
            return replies
        }
        let session = DaemonTerminalSession.patient(surface: 7) {
            DaemonClient(channel: try await link.openChannel(service: "daemon", args: [:]))
        }
        // This test owns the window, not expiry. Keep both timers outside its
        // one-minute hang guard; short request expiry has its own regression.
        session.inputRequestDeadline = .seconds(120)
        session.tailProbeDelay = .seconds(120)
        session.now = { 1000 }  // detached-input expiration is not under test
        session.start { _ in }
        defer { session.stop(); didWrite.finish() }
        try await waitUntil { session.isAttached }
        try #require(session.isAttached)
        var writes = written.makeAsyncIterator()
        let sends = { daemon.recorded.filter { $0["cmd"] as? String == "send" }.count }
        let cap = DaemonTerminalSession.maxInputInFlight
        #expect(cap >= 32)
        for n in 1...cap {
            session.send(Data("x".utf8))
            let received = await writes.next()
            try #require(received != nil, "write stream ended: \(session.lastError ?? "none")")
            try #require(sends() == n)
        }
        // The cap still holds: the next one waits for an answer (its drain ran and wrote nothing).
        session.send(Data("y".utf8))
        try await waitUntil("the drain of y") { !session.inputDrainPending }
        #expect(session.inputsInFlight == cap)
        #expect(sends() == cap)
    }

    /// One lost reply must not block later keystrokes after 500 ms. Request
    /// deadlines settle it; only the bounded in-flight window applies.
    @Test func anOldUnansweredSendDoesNotBlockLaterKeys() async throws {
        let daemon = FakeTerminalDaemon()
        daemon.unansweredSends = true
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        let session = DaemonTerminalSession.patient(surface: 7) {
            DaemonClient(channel: try await link.openChannel(service: "daemon", args: [:]))
        }
        var clock: TimeInterval = 1000
        session.now = { clock }
        session.tailProbeDelay = .seconds(60)
        session.start { _ in }
        try await waitUntil { session.isAttached }
        let sends = { daemon.recorded.filter { $0["cmd"] as? String == "send" }.count }
        session.send(Data("a".utf8))
        try await waitUntil { sends() == 1 }
        clock += 0.6
        session.send(Data("b".utf8))
        try await waitUntil { sends() == 2 }
        #expect(sends() == 2)
        session.stop()
    }

    @Test func lostFallbackReplyTimesOutAndNewInputWorksAfterReattach() async throws {
        let daemon = FakeTerminalDaemon()
        daemon.unansweredSends = true
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        let session = DaemonTerminalSession.patient(surface: 7) {
            DaemonClient(channel: try await link.openChannel(service: "daemon", args: [:]))
        }
        session.inputRequestDeadline = .milliseconds(50)
        var events: [TerminalSessionEvent] = []
        session.start { events.append($0) }
        try await waitUntil { session.isAttached }
        session.send(Data("a".utf8))
        try await waitUntil { events.contains(.inputNotSent(bytes: 1)) }
        #expect(session.inputsInFlight == 0)
        daemon.unansweredSends = false
        session.reconnect()
        try await waitUntil { session.isAttached }
        session.send(Data("b".utf8))
        try await waitUntil {
            daemon.recorded.last { $0["cmd"] as? String == "send" }?["bytes"] as? String == Data("b".utf8).base64EncodedString()
        }
        let sent = daemon.recorded.filter { $0["cmd"] as? String == "send" }
        #expect(sent.count == 2, "the uncertain first keystroke is never replayed")
        session.stop()
    }

    @Test func timedOutOrCancelledWritesAreNeverClassifiedAsSafeToReplay() {
        #expect(DaemonTerminalSession.inputDeliveryUncertain(LinkError(code: "write_timeout", message: "partial write")))
        #expect(DaemonTerminalSession.inputDeliveryUncertain(CancellationError()))
        #expect(!DaemonTerminalSession.inputDeliveryUncertain(LinkError(code: "not_written", message: "not submitted")))
    }

    /// TUI fast scroll: what one main-queue turn queues (a scroll frame's
    /// wheel reports, which Ghostty writes one by one) is one `send`.
    @Test func oneTurnsInputIsOneSend() async throws {
        let daemon = FakeTerminalDaemon()
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        let session = DaemonTerminalSession.patient(surface: 7) {
            DaemonClient(channel: try await link.openChannel(service: "daemon", args: [:]))
        }
        session.start { _ in }
        try await waitUntil { session.isAttached }
        let report = Data("\u{1B}[<64;4;6M".utf8)
        for _ in 0..<5 { session.send(report) }
        let sends = { daemon.recorded.filter { $0["cmd"] as? String == "send" }
            .compactMap { ($0["bytes"] as? String).flatMap { Data(base64Encoded: $0) } } }
        try await waitUntil { !sends().isEmpty }
        // Answered, with nothing left to drain: a second `send` would be written by now.
        try await waitUntil("the send answered") { session.inputsInFlight == 0 && !session.inputDrainPending }
        #expect(sends() == [Array(repeating: report, count: 5).reduce(Data(), +)])
    }

    /// The screen shows "Connecting to <Mac>…" until the attach succeeds,
    /// never made-up output.
    @Test func reportsConnectingThenAttached() async throws {
        let daemon = FakeTerminalDaemon()
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        let session = DaemonTerminalSession.patient(surface: 7) {
            DaemonClient(channel: try await link.openChannel(service: "daemon", args: [:]))
        }
        session.macName = "Studio"
        #expect(session.connectionState == .connecting(mac: "Studio"))
        var events: [TerminalSessionEvent] = []
        session.start { events.append($0) }
        #expect(events.first == .connection(.connecting(mac: "Studio")))
        try await waitUntil { events.contains(.connection(.attached)) }
        #expect(session.connectionState == .attached)
    }

    @Test func resizedEventResetsTheMirror() async throws {
        let session = DaemonTerminalSession.patient(surface: 7) { throw LinkError(code: "unused", message: "") }
        var events: [TerminalSessionEvent] = []
        session.start { events.append($0) }
        session.handle(FakeTerminalDaemon.line(["event": "output", "surface": 7, "data": Data("\u{1B}[?1049h".utf8).base64EncodedString()]))
        session.handle(FakeTerminalDaemon.line(["event": "resized", "surface": 7, "cols": 100, "rows": 30,
                                                "replay": Data("fresh".utf8).base64EncodedString()]))
        #expect(events.contains(.alternateScreen(false)))
        #expect(events.contains(.output(Data("\u{1B}c".utf8))))
        #expect(events.last == .output(Data("fresh".utf8)))
    }

    /// termqa V5-4: + → New Terminal made the open tab replay. The Mac sent
    /// `resized` at the grid the phone already mirrors (53x39): a change of
    /// the Mac's cell pixels only (`commit_geometry_for_runtime` sends a
    /// replay to byte mirrors for it). The phone's mirror already holds that
    /// state, so it keeps its screen: no reset, no second copy of the replay.
    @Test func aResizeAtTheSameGridDoesNotResetTheMirror() async throws {
        let session = DaemonTerminalSession.patient(surface: 7) { throw LinkError(code: "unused", message: "") }
        var events: [TerminalSessionEvent] = []
        session.start { events.append($0) }
        session.handle(FakeTerminalDaemon.line(["event": "vt-state", "surface": 7, "cols": 53, "rows": 39,
                                                "data": Data("screen".utf8).base64EncodedString()]))
        events.removeAll()
        session.handle(FakeTerminalDaemon.line(["event": "resized", "surface": 7, "cols": 53, "rows": 39,
                                                "replay": Data("screen".utf8).base64EncodedString()]))
        session.handle(FakeTerminalDaemon.line(["event": "output", "surface": 7, "data": Data("more".utf8).base64EncodedString()]))
        #expect(!events.contains(.output(Data("\u{1B}c".utf8))))
        #expect(events == [.output(Data("more".utf8))])
        // A different grid still resets.
        session.handle(FakeTerminalDaemon.line(["event": "resized", "surface": 7, "cols": 53, "rows": 42,
                                                "replay": Data("fresh".utf8).base64EncodedString()]))
        #expect(events.contains(.output(Data("\u{1B}c".utf8))))
        #expect(events.last == .output(Data("fresh".utf8)))
        // And then the same grid again does not.
        events.removeAll()
        session.handle(FakeTerminalDaemon.line(["event": "resized", "surface": 7, "cols": 53, "rows": 42,
                                                "replay": Data("fresh".utf8).base64EncodedString()]))
        #expect(events.isEmpty)
    }

    @Test func resizedEventKeepsATUIWithoutAnOffOnFlicker() async throws {
        let session = DaemonTerminalSession.patient(surface: 7) { throw LinkError(code: "unused", message: "") }
        var events: [TerminalSessionEvent] = []
        session.start { events.append($0) }
        session.handle(FakeTerminalDaemon.line(["event": "output", "surface": 7, "data": Data("\u{1B}[?1049h".utf8).base64EncodedString()]))
        events.removeAll()
        session.handle(FakeTerminalDaemon.line(["event": "resized", "surface": 7, "cols": 53, "rows": 24,
                                                "replay": Data("\u{1B}[?1049htop".utf8).base64EncodedString()]))
        #expect(!events.contains(.alternateScreen(false)))
        #expect(!events.contains(.alternateScreen(true)))
        #expect(session.isAlternateScreen)
    }

    /// The failure is kept for the log and said through the state (a quiet
    /// line by the composer), never written into the terminal: transport
    /// bytes on the stream read as live output and wiped the cached frame
    /// (Leo, 2026-11-12: "wack reconnection state / just show the cache").
    @Test func attachFailureIsSaidByTheStateNotTheTerminal() async throws {
        let daemon = FakeTerminalDaemon()
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        let session = DaemonTerminalSession.patient(surface: 9) {
            DaemonClient(channel: try await link.openChannel(service: "daemon", args: [:]))
        }
        session.reattachBackoff = []
        var events: [TerminalSessionEvent] = []
        session.start { events.append($0) }
        try await waitUntil { session.lastError != nil }
        #expect(session.lastError?.contains("unknown surface") == true)
        try await waitUntil { if case .failed = session.connectionState { true } else { false } }
        #expect(!events.contains { if case .output = $0 { true } else { false } })
    }

    /// The link dropped (background, transport switch, Mac restart): the
    /// channel ends with no `detached` event. The tab must not die; when the
    /// link is back it attaches again, resets the mirror before the replay,
    /// and puts its size back.
    @Test func reattachesAfterTheLinkDrops() async throws {
        let daemon = FakeTerminalDaemon()
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        let channels = ChannelLog()
        let session = DaemonTerminalSession.patient(surface: 7) {
            DaemonClient(channel: try await channels.open(on: link))
        }
        // This fake Mac replays its own 80x24 grid and never answers the
        // phone's 54x42 claim with a resize, so the page holds that grid
        // until the claim's wait ends (it never draws a grid it did not ask
        // for while its claim may still bring its own back); shortened here.
        session.reclaimWait = .milliseconds(20)
        var events: [TerminalSessionEvent] = []
        session.start { events.append($0) }
        session.resize(columns: 54, rows: 42)
        try await waitUntil { session.isAttached }
        try await waitUntil { daemon.recorded.contains { $0["cmd"] as? String == "resize-surface" } }

        try await linkDrops(channels, under: session, reason: "link dropped")
        #expect(!events.contains(.exited(code: 0)), "a dropped link is not the end of the terminal")

        let before = events.count
        channels.restoreLink()
        session.reconnect()
        try await waitUntil { session.isAttached }
        try await waitUntil { daemon.recorded.filter { $0["cmd"] as? String == "resize-surface" }.count == 2 }
        try await waitUntil { events[before...].contains(.output(Data("hello\r\n$ ".utf8))) }
        let after = Array(events[before...])
        let reset = after.firstIndex(of: .output(Data("\u{1B}c".utf8)))
        let replay = after.firstIndex(of: .output(Data("hello\r\n$ ".utf8)))
        #expect(reset != nil && replay != nil && reset! < replay!)
        #expect(daemon.recorded.filter { $0["cmd"] as? String == "attach-surface" }.count == 2)

        // Input typed after the reconnect goes out on the new channel.
        session.send(Data("x".utf8))
        try await waitUntil { daemon.recorded.contains { $0["cmd"] as? String == "send" } }
    }

    /// termfix-r13 D2 (T-LIFE-17 over `top`): a reattach to a terminal that
    /// is on the alternate screen, and still is, never tells the screen it
    /// left it. Leaving and re-entering switched the page out of TUI mode
    /// with nothing held over it: blank (cursor only) for ~170 ms, then a
    /// half-drawn screen.
    @Test func aReattachToATUIStaysOnTheAlternateScreen() async throws {
        let daemon = FakeTerminalDaemon()
        daemon.replay = "\u{1B}[?1049htop"
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        let channels = ChannelLog()
        let session = DaemonTerminalSession.patient(surface: 7) {
            DaemonClient(channel: try await channels.open(on: link))
        }
        var events: [TerminalSessionEvent] = []
        session.start { events.append($0) }
        try await waitUntil { session.isAttached && session.isAlternateScreen }
        try await linkDrops(channels, under: session, reason: "link dropped")

        let before = events.count
        channels.restoreLink()
        session.reconnect()
        try await waitUntil { session.isAttached }
        let after = Array(events[before...])
        #expect(!after.contains(.alternateScreen(false)), "the page left TUI mode during the reattach: \(after)")
        #expect(after.contains(.output(Data("\u{1B}c".utf8))))
        #expect(session.isAlternateScreen)

        // A replay that is back on the primary screen (the program quit
        // during the drop) leaves TUI mode before its rows.
        try await linkDrops(channels, under: session, reason: "link dropped")
        daemon.replay = "hello\r\n$ "
        daemon.afterAttach = nil
        let mark = events.count
        channels.restoreLink()
        session.reconnect()
        try await waitUntil { session.isAttached }
        let primary = Array(events[mark...])
        let off = try #require(primary.firstIndex(of: .alternateScreen(false)))
        let rows = try #require(primary.firstIndex(of: .output(Data("hello\r\n$ ".utf8))))
        #expect(off < rows)
    }

    /// termfix-r13 D4 (T-LIFE-13): the Mac is gone; the session says so
    /// (offline, not "Reattaching…" forever) and attaches again by itself.
    @Test func aDroppedSessionShowsOfflineWhileTheMacIsGone() async throws {
        let daemon = FakeTerminalDaemon()
        daemon.afterAttach = nil
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        let channels = ChannelLog()
        let session = DaemonTerminalSession.patient(surface: 7) {
            DaemonClient(channel: try await channels.open(on: link))
        }
        session.macName = "mini"
        var events: [TerminalSessionEvent] = []
        session.start { events.append($0) }
        try await waitUntil { session.isAttached }
        // Attached, the Mac being called offline changes nothing on screen.
        session.setMacOffline(true)
        #expect(session.connectionState == .attached)
        session.setMacOffline(false)

        try await linkDrops(channels, under: session, reason: "link dropped")
        #expect(session.connectionState == .reattaching(mac: "mini"))
        session.setMacOffline(true)
        #expect(session.connectionState == .offline(mac: "mini"))
        #expect(events.last == .connection(.offline(mac: "mini")))
        #expect(TerminalConnectionState.offline(mac: "mini").label == "mini is offline")

        session.setMacOffline(false)
        #expect(events.last == .connection(.reattaching(mac: "mini")))
        let back = events.count
        channels.restoreLink()
        session.reconnect()
        try await waitUntil { session.isAttached }
        #expect(events[back...].contains(.connection(.attached)))
    }

    /// termfix-r13 D5 (T-INPUT-17): keys typed while the Mac is down are not
    /// queued silently and run minutes later. Keys from a short blip still
    /// go once the terminal is back; older ones are dropped and the screen
    /// is told, so it can say they were not sent.
    @Test func staleInputIsNeverSentAfterAReattach() async throws {
        let daemon = FakeTerminalDaemon()
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        let channels = ChannelLog()
        let session = DaemonTerminalSession.patient(surface: 7) {
            DaemonClient(channel: try await channels.open(on: link))
        }
        var clock: TimeInterval = 1000
        session.now = { clock }
        var events: [TerminalSessionEvent] = []
        session.start { events.append($0) }
        try await waitUntil { session.isAttached }
        try await linkDrops(channels, under: session, reason: "link dropped")

        // Typed during the outage, then the Mac is back 15 minutes later.
        session.send(Data("echo STALE\r".utf8))
        clock += 15 * 60
        channels.restoreLink()
        session.reconnect()
        try await waitUntil { session.isAttached }
        try await waitUntil { events.contains(.inputNotSent(bytes: 11)) }
        #expect(!daemon.recorded.contains { $0["cmd"] as? String == "send" }, "a stale command ran on the Mac")

        // A blip: typed and the terminal back within the bound, sent once.
        try await linkDrops(channels, under: session, reason: "blip")
        session.send(Data("x".utf8))
        clock += DaemonTerminalSession.inputHoldLimit / 2
        channels.restoreLink()
        session.reconnect()
        try await waitUntil { daemon.recorded.contains { $0["cmd"] as? String == "send" } }
        let sends = daemon.recorded.filter { $0["cmd"] as? String == "send" }
        #expect(sends.count == 1)
        #expect(sends.first?["bytes"] as? String == Data("x".utf8).base64EncodedString())
    }

    /// Leo on LTE, 2026-11-12 ("thjs chatters too often with connectivity"): keys typed
    /// over a blip shorter than the hold go once the terminal is back, in order, each once,
    /// and nothing tells the screen they were not sent.
    @Test func keysTypedDuringABlipGoInOrderWithNoNotice() async throws {
        let daemon = FakeTerminalDaemon()
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        let channels = ChannelLog()
        let session = DaemonTerminalSession.patient(surface: 7) {
            DaemonClient(channel: try await channels.open(on: link))
        }
        var clock: TimeInterval = 1000
        session.now = { clock }
        var events: [TerminalSessionEvent] = []
        session.start { events.append($0) }
        try await waitUntil { session.isAttached }
        try await linkDrops(channels, under: session, reason: "LTE blip")

        // Typed over 8 s of the blip (more than the old 2 s hold), then the link is back.
        for key in ["g", "i", "t", "\r"] {
            session.send(Data(key.utf8))
            clock += 2
        }
        #expect(DaemonTerminalSession.inputHoldLimit >= 10)
        channels.restoreLink()
        session.reconnect()
        try await waitUntil { session.isAttached }
        let typed = { daemon.recorded.filter { $0["cmd"] as? String == "send" }
            .compactMap { ($0["bytes"] as? String).flatMap { Data(base64Encoded: $0) } }
            .reduce(into: Data()) { $0.append($1) } }
        try await waitUntil { typed() == Data("git\r".utf8) }
        for _ in 0..<50 { await Task.yield() }
        #expect(typed() == Data("git\r".utf8), "each key once, in order")
        #expect(!events.contains { if case .inputNotSent = $0 { true } else { false } })
    }

    /// Past the hold the keys are dropped and the screen says so: a real outage, not a blip.
    @Test func keysTypedDuringAnOutagePastTheHoldAreDroppedWithANotice() async throws {
        let daemon = FakeTerminalDaemon()
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        let channels = ChannelLog()
        let session = DaemonTerminalSession.patient(surface: 7) {
            DaemonClient(channel: try await channels.open(on: link))
        }
        var clock: TimeInterval = 1000
        session.now = { clock }
        var events: [TerminalSessionEvent] = []
        session.start { events.append($0) }
        try await waitUntil { session.isAttached }
        try await linkDrops(channels, under: session, reason: "outage")

        session.send(Data("ls\r".utf8))
        clock += DaemonTerminalSession.inputHoldLimit + 0.5
        channels.restoreLink()
        session.reconnect()
        try await waitUntil { session.isAttached }
        try await waitUntil { events.contains(.inputNotSent(bytes: 3)) }
        #expect(!daemon.recorded.contains { $0["cmd"] as? String == "send" })
    }

    /// The hold is bounded by bytes too: a long paste into a dead link is dropped at once
    /// (with the notice), never replayed whole when the link comes back.
    @Test func theHoldIsBoundedByBytes() async throws {
        let daemon = FakeTerminalDaemon()
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        let channels = ChannelLog()
        let session = DaemonTerminalSession.patient(surface: 7) {
            DaemonClient(channel: try await channels.open(on: link))
        }
        session.now = { 1000 }
        var events: [TerminalSessionEvent] = []
        session.start { events.append($0) }
        try await waitUntil { session.isAttached }
        try await linkDrops(channels, under: session, reason: "blip")

        session.send(Data("a".utf8))
        session.send(Data(repeating: UInt8(ascii: "x"), count: DaemonTerminalSession.inputHoldBytes))
        #expect(events.contains(.inputNotSent(bytes: DaemonTerminalSession.inputHoldBytes + 1)))
        channels.restoreLink()
        session.reconnect()
        try await waitUntil { session.isAttached }
        for _ in 0..<50 { await Task.yield() }
        #expect(!daemon.recorded.contains { $0["cmd"] as? String == "send" })
    }

    /// r13 review: keys typed over more than the hold limit while detached
    /// are dropped all together, and input is refused until the next attach:
    /// never only the last 2 s of a command (`mp\r` of `ls -la /tmp\r`).
    @Test func noFragmentOfACommandRunsAfterAnOutage() async throws {
        let daemon = FakeTerminalDaemon()
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        let channels = ChannelLog()
        let session = DaemonTerminalSession.patient(surface: 7) {
            DaemonClient(channel: try await channels.open(on: link))
        }
        var clock: TimeInterval = 1000
        session.now = { clock }
        var events: [TerminalSessionEvent] = []
        session.start { events.append($0) }
        try await waitUntil { session.isAttached }
        try await linkDrops(channels, under: session, reason: "link dropped")

        session.send(Data("ls -la /t".utf8))
        clock += DaemonTerminalSession.inputHoldLimit + 1
        session.send(Data("mp\r".utf8))
        channels.restoreLink()
        session.reconnect()
        try await waitUntil { session.isAttached }
        try await waitUntil { events.contains(.inputNotSent(bytes: 12)) }
        #expect(!daemon.recorded.contains { $0["cmd"] as? String == "send" }, "a fragment of the command ran on the Mac")

        // Attached again: typing works.
        session.send(Data("x".utf8))
        try await waitUntil { daemon.recorded.contains { $0["cmd"] as? String == "send" } }
        #expect(daemon.recorded.filter { $0["cmd"] as? String == "send" }.first?["bytes"] as? String == Data("x".utf8).base64EncodedString())
    }

    /// Leo, 2026-11-12: "thjs chatters too often with connectivity". Ghostty
    /// answers terminal queries and reports focus by itself; those replies
    /// are no keys the person typed. Through an outage they are dropped,
    /// never held, never said as "Keys typed while your Mac was unreachable
    /// were not sent", and never make the session refuse the person's next keys.
    /// Aziz, 2026-12-12: "Keys typed while your Mac was unreachable were not sent." sat over a
    /// working terminal for 6 minutes. The session says when the person's keys reached the
    /// Mac again, so the screen can take the notice down: after the Mac answers the `send`,
    /// not when the link returns, and never for a reply the terminal wrote by itself.
    @Test func keysThatReachTheMacAfterAnOutageAreSaidSent() async throws {
        let daemon = FakeTerminalDaemon()
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        let channels = ChannelLog()
        let session = DaemonTerminalSession.patient(surface: 7) {
            DaemonClient(channel: try await channels.open(on: link))
        }
        var clock: TimeInterval = 1000
        session.now = { clock }
        var events: [TerminalSessionEvent] = []
        session.start { events.append($0) }
        try await waitUntil { session.isAttached }
        try await linkDrops(channels, under: session, reason: "link dropped")
        let sends = { daemon.recorded.filter { $0["cmd"] as? String == "send" }.count }
        let saidSent = { events.filter { if case .inputSent = $0 { true } else { false } } }

        // Keys typed in the outage are dropped past the hold, and said so.
        session.send(Data("ls".utf8))
        clock += DaemonTerminalSession.inputHoldLimit + 1
        channels.restoreLink()
        session.reconnect()
        try await waitUntil { session.isAttached }
        try await waitUntil { events.contains(.inputNotSent(bytes: 2)) }
        #expect(sends() == 0)
        // The link is back: nothing the person typed has arrived yet.
        #expect(saidSent().isEmpty)

        // A reply the terminal wrote by itself goes out: no key of the person's.
        session.sendReply(Data("\u{1B}[I".utf8))
        try await waitUntil { sends() == 1 }
        try await Task.sleep(for: .milliseconds(100)) // test: the reply's answer comes back
        #expect(saidSent().isEmpty)

        // The person's next key reaches the Mac.
        session.send(Data("pwd".utf8))
        try await waitUntil { sends() == 2 }
        try await waitUntil { !saidSent().isEmpty }
        #expect(saidSent() == [.inputSent(bytes: 3)])
    }

    @Test func terminalRepliesInAnOutageNeverSayKeysWereNotSent() async throws {
        let daemon = FakeTerminalDaemon()
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        let channels = ChannelLog()
        let session = DaemonTerminalSession.patient(surface: 7) {
            DaemonClient(channel: try await channels.open(on: link))
        }
        var clock: TimeInterval = 1000
        session.now = { clock }
        var events: [TerminalSessionEvent] = []
        session.start { events.append($0) }
        try await waitUntil { session.isAttached }
        try await linkDrops(channels, under: session, reason: "link dropped")

        // A focus report and a cursor report while the Mac is unreachable,
        // then the outage outlasts the hold limit.
        session.sendReply(Data("\u{1B}[O".utf8))
        session.sendReply(Data("\u{1B}[12;1R".utf8))
        clock += DaemonTerminalSession.inputHoldLimit + 1
        channels.restoreLink()
        session.reconnect()
        try await waitUntil { session.isAttached }

        // The person types after the reattach: it goes, and nothing was said.
        session.send(Data("x".utf8))
        try await waitUntil { daemon.recorded.contains { $0["cmd"] as? String == "send" } }
        let sends = daemon.recorded.filter { $0["cmd"] as? String == "send" }
        #expect(sends.count == 1)
        #expect(sends.first?["bytes"] as? String == Data("x".utf8).base64EncodedString())
        #expect(!events.contains { if case .inputNotSent = $0 { true } else { false } })

        // Attached, a reply goes out like a key.
        session.sendReply(Data("\u{1B}[I".utf8))
        try await waitUntil { daemon.recorded.filter { $0["cmd"] as? String == "send" }.count == 2 }
    }

    /// Review of the reply split: a reply written when the channel fails is
    /// no key the person typed. It is never said as not sent, and the keys
    /// typed after the reattach go.
    @Test func aWrittenReplyLostWithTheChannelSaysNothing() async throws {
        let daemon = FakeTerminalDaemon()
        daemon.unansweredSends = true
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        let channels = ChannelLog()
        let session = DaemonTerminalSession.patient(surface: 7) {
            DaemonClient(channel: try await channels.open(on: link))
        }
        var events: [TerminalSessionEvent] = []
        session.now = { 1000 }
        session.start { events.append($0) }
        try await waitUntil { session.isAttached }
        let sends = { daemon.recorded.filter { $0["cmd"] as? String == "send" }.count }
        session.sendReply(Data("\u{1B}[O".utf8))
        try await waitUntil { sends() == 1 }
        try await linkDrops(channels, under: session, reason: "link dropped")
        daemon.unansweredSends = false
        channels.restoreLink()
        session.reconnect()
        try await waitUntil { session.isAttached }
        session.send(Data("x".utf8))
        try await waitUntil { sends() >= 2 }
        let last = daemon.recorded.last { $0["cmd"] as? String == "send" }
        #expect(last?["bytes"] as? String == Data("x".utf8).base64EncodedString())
        #expect(!events.contains { if case .inputNotSent = $0 { true } else { false } })
    }

    /// termqa D3: right after the Mac's host restarts, a reattach can be refused
    /// ("unknown surface") for a moment. The screen keeps its last frame: no
    /// mirror reset and no error line until an attach succeeds, then the
    /// reset and the replay, in that order.
    @Test func aRefusedReattachKeepsTheLastFrameAndRetries() async throws {
        let daemon = FakeTerminalDaemon()
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        let channels = ChannelLog()
        let session = DaemonTerminalSession.patient(surface: 7) {
            DaemonClient(channel: try await channels.open(on: link))
        }
        var events: [TerminalSessionEvent] = []
        session.start { events.append($0) }
        try await waitUntil { session.isAttached }
        try await linkDrops(channels, under: session, reason: "host restarted")

        daemon.failNextAttaches = 2
        let before = events.count
        channels.restoreLink()
        session.reconnect()
        try await waitUntil { session.isAttached }
        let after = Array(events[before...])
        let outputs = after.compactMap { event -> String? in
            if case .output(let data) = event { return String(decoding: data, as: UTF8.self) }
            return nil
        }
        // Nothing reached the screen before the good attach: no reset, no "[unknown surface]" line, no stray output.
        #expect(outputs.first == "\u{1B}c")
        #expect(!outputs.contains { $0.contains("unknown surface") || $0.contains("stale") })
        #expect(outputs.contains("hello\r\n$ "))
        #expect(daemon.recorded.filter { $0["cmd"] as? String == "attach-surface" }.count == 4)
    }

    /// termqa D8: the Mac's own window sets this terminal's grid (39 rows),
    /// so the phone's 42 is overruled. A reattach attaches at the Mac's size
    /// and does not ask for 42 again: the PTY is not resized away and back
    /// (each resize made Codex redraw its whole transcript over the link).
    @Test func aReattachKeepsAnOverruledSize() async throws {
        let daemon = FakeTerminalDaemon()
        daemon.initialSize = true
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        let channels = ChannelLog()
        let session = DaemonTerminalSession.patient(surface: 7) {
            DaemonClient(channel: try await channels.open(on: link))
        }
        session.start { _ in }
        session.resize(columns: 53, rows: 42)
        try await waitUntil { session.isAttached }
        let first = try #require(daemon.recorded.first { $0["cmd"] as? String == "attach-surface" })
        #expect(first["rows"] as? Int == 42)
        // The Mac keeps 39 rows.
        session.handle(FakeTerminalDaemon.line(["event": "resized", "surface": 7, "cols": 53, "rows": 39,
                                                "replay": Data("x".utf8).base64EncodedString()]))
        try await linkDrops(channels, under: session, reason: "background")
        let resizesBefore = daemon.recorded.filter { $0["cmd"] as? String == "resize-surface" }.count
        channels.restoreLink()
        session.reconnect()
        try await waitUntil { session.isAttached }
        let second = try #require(daemon.recorded.last { $0["cmd"] as? String == "attach-surface" })
        #expect(second["cols"] as? Int == 53)
        #expect(second["rows"] as? Int == 39)
        session.send(Data("x".utf8))
        try await waitUntil { daemon.recorded.contains { $0["cmd"] as? String == "send" } }
        #expect(daemon.recorded.filter { $0["cmd"] as? String == "resize-surface" }.count == resizesBefore)
        // A new phone grid asks again.
        session.resize(columns: 53, rows: 40)
        try await waitUntil { daemon.recorded.filter { $0["cmd"] as? String == "resize-surface" }.count == resizesBefore + 1 }
    }

    /// A Mac that keeps a grid wider than the phone's (it was active last) is
    /// never claimed as the phone's own size: the phone renders into its own
    /// grid, so a reattach at the Mac's 113 columns told the daemon the phone
    /// shows 113 and kept the PTY there: a Claude Code session overprinted and
    /// cut every row on the phone (2026-10-23). The reattach asks for the
    /// phone's own grid again.
    @Test func aReattachNeverClaimsAWiderMacGrid() async throws {
        let daemon = FakeTerminalDaemon()
        daemon.initialSize = true
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        let channels = ChannelLog()
        let session = DaemonTerminalSession.patient(surface: 7) {
            DaemonClient(channel: try await channels.open(on: link))
        }
        session.start { _ in }
        session.resize(columns: 53, rows: 42)
        try await waitUntil { session.isAttached }
        // The Mac keeps its own 113x84.
        session.handle(FakeTerminalDaemon.line(["event": "resized", "surface": 7, "cols": 113, "rows": 84,
                                                "replay": Data("x".utf8).base64EncodedString()]))
        try await linkDrops(channels, under: session, reason: "background")
        channels.restoreLink()
        session.reconnect()
        try await waitUntil { session.isAttached }
        let second = try #require(daemon.recorded.last { $0["cmd"] as? String == "attach-surface" })
        #expect(second["cols"] as? Int == 53)
        #expect(second["rows"] as? Int == 42)
    }

    /// The terminal channel says it is a phone before it attaches, so the
    /// Mac's daemon holds the grid when the phone's link drops (termqa V2-5:
    /// no resize away and back, so Codex keeps its scrollback).
    @Test func theTerminalChannelSaysItIsAPhoneBeforeAttaching() async throws {
        let daemon = FakeTerminalDaemon()
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        let session = DaemonTerminalSession.patient(
            surface: 7,
            clientInfo: ["name": "Test iPhone", "kind": "ios", "device_kind": "iphone", "device_id": "d1"]
        ) {
            DaemonClient(channel: try await link.openChannel(service: "daemon", args: [:]))
        }
        var attached = false
        session.start { if $0 == .connection(.attached) { attached = true } }
        try await waitUntil { attached }
        let order = daemon.recorded.compactMap { $0["cmd"] as? String }
        let info = try #require(daemon.recorded.first { $0["cmd"] as? String == "set-client-info" })
        #expect(info["device_kind"] as? String == "iphone")
        #expect(order.firstIndex(of: "set-client-info")! < order.firstIndex(of: "attach-surface")!)
    }

    /// A stream end with no id to ask the Mac by ends the terminal (``DaemonTerminalDetach``):
    /// the page hears it as an event, and no text goes into the terminal.
    @Test func detachedEventWithNoIdToAskEndsTheTerminal() async throws {
        let session = DaemonTerminalSession.patient(surface: 7) { throw LinkError(code: "unused", message: "") }
        var events: [TerminalSessionEvent] = []
        session.start { events.append($0) }
        session.handle(FakeTerminalDaemon.line(["event": "detached", "surface": 7]))
        #expect(events.contains(.closedOnMac))
        #expect(!events.contains { if case .output = $0 { true } else { false } })
    }
}

/// Makes the next `failSends` writes of `send` requests fail, as a channel
/// whose write died; other writes pass.
final class WriteGate: @unchecked Sendable {
    private let lock = NSLock()
    private var failing = 0
    var failSends: Int {
        get { lock.withLock { failing } }
        set { lock.withLock { failing = newValue } }
    }
    func shouldFail(_ data: Data) -> Bool {
        guard String(decoding: data, as: UTF8.self).contains("\"cmd\":\"send\"") else { return false }
        return lock.withLock {
            guard failing > 0 else { return false }
            failing -= 1
            return true
        }
    }
}

final class GatedChannel: LinkChannel, @unchecked Sendable {
    private let inner: any LinkChannel
    private let gate: WriteGate
    init(_ inner: any LinkChannel, gate: WriteGate) {
        self.inner = inner
        self.gate = gate
    }
    var id: UInt32 { inner.id }
    func send(_ data: Data) async throws {
        if gate.shouldFail(data) {
            await inner.close(code: "link_closed", reason: "write failed")
            throw LinkError(code: "link_closed", message: "write failed")
        }
        try await inner.send(data)
    }
    func receive() async throws -> Data? { try await inner.receive() }
    func close(code: String, reason: String) async { await inner.close(code: code, reason: reason) }
}

/// A daemon channel that holds the first input reply and blocks the probe's
/// ping write. It lets the regression deliver the input ACK while cancellation
/// is inside `DaemonClient.submit("ping")`.
final class ProbeCancellationChannel: LinkChannel, @unchecked Sendable {
    let id: UInt32 = 1
    private let daemon = FakeTerminalDaemon()
    private let lock = NSLock()
    private let stream: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private var iterator: AsyncStream<Data>.Iterator
    private let pingGate: AsyncStream<Void>.Continuation
    private let pingRelease: AsyncStream<Void>.Continuation
    private let pingReleaseStream: AsyncStream<Void>
    let pingStarted: AsyncStream<Void>
    private var heldInputID: String?
    private var count = 0
    private(set) var closed = false

    var inputCount: Int { lock.withLock { count } }

    init() {
        (stream, continuation) = AsyncStream.makeStream()
        iterator = stream.makeAsyncIterator()
        let (started, startedContinuation) = AsyncStream<Void>.makeStream()
        pingStarted = started
        pingGate = startedContinuation
        let (releaseStream, releaseContinuation) = AsyncStream<Void>.makeStream()
        pingRelease = releaseContinuation
        pingReleaseStream = releaseStream
        daemon.unansweredSends = true
    }

    func send(_ data: Data) async throws {
        for line in data.split(separator: 0x0A) {
            let lineData = Data(line)
            guard let object = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let command = object["cmd"] as? String else { continue }
            if command == "ping" {
                pingGate.yield(())
                var release = pingReleaseStream.makeAsyncIterator()
                _ = await release.next()
                continue
            }
            if command == "send" {
                lock.withLock {
                    count += 1
                    if heldInputID == nil { heldInputID = object["id"] as? String }
                }
            }
            for reply in daemon.respond("daemon", lineData) { continuation.yield(reply) }
        }
    }

    func receive() async throws -> Data? { await iterator.next() }

    func releaseInputAck() {
        let id = lock.withLock { heldInputID }
        guard let id else { return }
        daemon.unansweredSends = false
        continuation.yield(FakeTerminalDaemon.line(["id": id, "ok": true, "data": [:]]))
    }

    func releasePing() { pingRelease.yield(()) }

    func close(code: String, reason: String) async {
        lock.withLock { closed = true }
        continuation.finish()
    }
}

final class ChannelLog: @unchecked Sendable {
    private let lock = NSLock()
    private var channels: [any LinkChannel] = []
    private var down = false
    private var refused = 0
    func append(_ channel: any LinkChannel) { lock.withLock { channels.append(channel) } }
    var last: (any LinkChannel)? { lock.withLock { channels.last } }

    /// Opens the session's daemon channel on `link` and logs it. While the link is down there is
    /// no link to open one on: the open fails `no-link`, as the app's opens do
    /// (`LiveCoordinator+Links`).
    func open(on link: MockMacLink) async throws -> any LinkChannel {
        let isDown = lock.withLock { () -> Bool in
            if down { refused += 1 }
            return down
        }
        if isDown { throw LinkError(code: "no-link", message: "Not connected to the Mac") }
        let channel = try await link.openChannel(service: "daemon", args: [:])
        append(channel)
        return channel
    }

    /// Opens refused while the link was down.
    var refusedOpens: Int { lock.withLock { refused } }

    /// The link drops: the open channel closes as a dropped link's channels do, and opens fail
    /// until ``restoreLink()``.
    func dropLink(reason: String) async {
        takeLinkDown()
        await last?.close(code: "link_closed", reason: reason)
    }

    /// Opens fail from now until ``restoreLink()``; the channel stays as it is (a test whose
    /// channel fails by itself, a write that fails, has the link go with it).
    func takeLinkDown() { lock.withLock { down = true } }

    /// The link is back: opens work again (its return reattaches the session: `reconnect()`).
    func restoreLink() { lock.withLock { down = false } }
}

/// The link drops under `session`, and the session's own reattach (``DaemonTerminalSession``
/// attaches again at once when a channel ends) has found no link: the session waits detached,
/// "Reattaching…", until the test brings the link back. A test that closed the channel and left
/// the link up raced that reattach: it saw the detached session only when its poll woke before
/// the reattach was done, which a busy runner made rare (T38: `staleInputIsNeverSentAfterAReattach`
/// typed into a session that was attached again and ran its "stale" command). The wait ends once
/// the session has taken the refusal (its attach is over): a `reconnect()` while that attach is on
/// its way does nothing, and the session then waits for a link that is already back.
@MainActor
func linkDrops(_ channels: ChannelLog, under session: DaemonTerminalSession, reason: String,
              sourceLocation: SourceLocation = #_sourceLocation) async throws {
    let refused = channels.refusedOpens
    await channels.dropLink(reason: reason)
    try await waitUntil("the session's own reattach to find no link", sourceLocation: sourceLocation) {
        channels.refusedOpens > refused && !session.isAttached && !session.isAttaching
    }
}

/// Verifier round 3: every reattach logged `attach surface 14: unknown surface
/// 14` and retried it six times: the session of a tab closed earlier (its
/// host kept for the card) was attached again on every new link.
@Suite struct ReattachSurfacesTests {
    /// After the Mac's daemon restarted, the session's surface is gone and its
    /// host id changed; its public id (`terminal_resource_id`) still matches.
    @Test func aRenumberedTerminalStillReattachesByItsPublicID() throws {
        let tab: [String: Any] = ["surface": 269, "kind": "pty", "title": "zsh", "terminal_id": "9a3aaba09e1e4e20b5cb5f9f8f9bc2dc",
                                  "terminal_resource_id": "term_cfa558e1dfd01470a3ed86f97ad61d13"]
        let reply = try JSONSerialization.data(withJSONObject: ["ok": true, "data": ["workspaces": [
            ["id": 1, "key": "ws1", "name": "w", "screens": [["active": true, "active_pane": 1, "panes": [["id": 1, "active_tab": 0, "tabs": [tab]]]]]],
        ]]])
        let tree = try DaemonTree(reply: reply, macID: "m")
        #expect(DaemonTerminalSession.shouldReattach(surface: 25, terminalID: "term_cfa558e1dfd01470a3ed86f97ad61d13", tree: tree))
        #expect(!DaemonTerminalSession.shouldReattach(surface: 25, terminalID: "term_other", tree: tree))
        #expect(DaemonTerminalSession.shouldReattach(surface: 269, terminalID: nil, tree: tree))
    }

    @Test func aClosedTabsSurfaceIsNotAttachedAgain() {
        #expect(DaemonTerminalSession.surfacesToReattach([14, 16, 17], tree: [16, 17]) == [16, 17])
    }

    @Test func beforeTheTreeIsKnownEverySessionReattaches() {
        #expect(DaemonTerminalSession.surfacesToReattach([14, 16], tree: nil) == [14, 16])
    }
}

/// transport-verify-20261019.md defect 2: after the Mac's daemon restarts it
/// numbers its surfaces again, so the phone's open terminal stayed
/// "Reattaching…" and printed `[unknown surface 15]`. A reattach finds the
/// terminal by its durable id (`resolve-terminal`), and a terminal the Mac no
/// longer has ends with a clear line instead of waiting forever.
@MainActor @Suite struct TerminalRenumberTests {

    func session(_ daemon: FakeTerminalDaemon, _ channels: ChannelLog) -> DaemonTerminalSession {
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        let session = DaemonTerminalSession.patient(surface: 7, terminalID: "term_a") {
            DaemonClient(channel: try await channels.open(on: link))
        }
        session.reattachBackoff = [0.02, 0.02, 0.02]
        return session
    }

    @Test func aReattachFollowsTheTerminalToItsNewSurface() async throws {
        let daemon = FakeTerminalDaemon()
        daemon.terminals = ["term_a": 7]
        let channels = ChannelLog()
        let session = session(daemon, channels)
        var events: [TerminalSessionEvent] = []
        session.start { events.append($0) }
        try await waitUntil { session.isAttached }
        try await linkDrops(channels, under: session, reason: "Mac app restarted")

        // The daemon came back and put the terminal on surface 15.
        daemon.liveSurface = 15
        daemon.terminals = ["term_a": 15]
        let before = events.count
        channels.restoreLink()
        session.reconnect()
        try await waitUntil { session.isAttached }
        #expect(session.surface == 15)
        #expect(daemon.recorded.last { $0["cmd"] as? String == "attach-surface" }?["surface"] as? Int == 15)
        let after = events[before...].compactMap { event -> String? in
            if case .output(let data) = event { return String(decoding: data, as: UTF8.self) }
            return nil
        }
        #expect(!after.contains { $0.contains("unknown surface") })
        #expect(after.contains("hello\r\n$ "), "the new surface's replay shows")
        session.send(Data("x".utf8))
        try await waitUntil { daemon.recorded.contains { $0["cmd"] as? String == "send" } }
        #expect(daemon.recorded.last { $0["cmd"] as? String == "send" }?["surface"] as? Int == 15)
    }

    @Test func aTerminalTheMacNoLongerHasEndsWithAClearLine() async throws {
        let daemon = FakeTerminalDaemon()
        daemon.terminals = ["term_a": 7]
        let channels = ChannelLog()
        let session = session(daemon, channels)
        var events: [TerminalSessionEvent] = []
        session.start { events.append($0) }
        try await waitUntil { session.isAttached }
        try await linkDrops(channels, under: session, reason: "Mac app restarted")

        daemon.liveSurface = 15
        daemon.terminals = [:]
        channels.restoreLink()
        session.reconnect()
        try await waitUntil { events.contains(.closedOnMac) }
        let text = events.compactMap { event -> String? in
            if case .output(let data) = event { return String(decoding: data, as: UTF8.self) }
            return nil
        }.joined()
        // Said in the page's top toast, never written into the terminal.
        #expect(!text.contains("no longer open on the Mac"))
        #expect(!events.contains { if case .exited = $0 { true } else { false } }, "gone is not an exit")
        #expect(session.connectionState != .reattaching(mac: nil), "never stuck reattaching")
        // Never attached to whatever the old number names now.
        #expect(daemon.recorded.filter { $0["cmd"] as? String == "attach-surface" }.count == 1)
    }

    /// PR #22555 review: a terminal whose shell exited during the outage
    /// says so at once; it never waits "Reattaching…" and never offers a futile
    /// "Type to try again".
    @Test func aTerminalThatExitedWhileAwaySaysSoAtOnce() async throws {
        let daemon = FakeTerminalDaemon()
        daemon.terminals = ["term_a": 7]
        let channels = ChannelLog()
        let session = session(daemon, channels)
        var events: [TerminalSessionEvent] = []
        session.start { events.append($0) }
        try await waitUntil { session.isAttached }
        try await linkDrops(channels, under: session, reason: "link dropped")

        daemon.exited = ["term_a"]
        channels.restoreLink()
        session.reconnect()
        try await waitUntil { events.contains(.exited(code: 0)) }
        let text = events.compactMap { event -> String? in
            if case .output(let data) = event { return String(decoding: data, as: UTF8.self) }
            return nil
        }.joined()
        // Said in the page's top toast ("Process exited"), never written into the terminal.
        #expect(!text.contains("exited"))
        #expect(!text.contains("Type to try again"))
        #expect(daemon.recorded.filter { $0["cmd"] as? String == "resolve-terminal" }.count == 1, "no retry round")
    }

    /// Review finding 1: a daemon still adopting its terminals answers a null
    /// surface for a moment; the reattach waits and attaches, never ends.
    @Test func aTerminalNotOnASurfaceYetIsWaitedFor() async throws {
        let daemon = FakeTerminalDaemon()
        daemon.terminals = ["term_a": 7]
        let channels = ChannelLog()
        let session = session(daemon, channels)
        var events: [TerminalSessionEvent] = []
        session.start { events.append($0) }
        try await waitUntil { session.isAttached }
        try await linkDrops(channels, under: session, reason: "Mac app restarted")
        daemon.liveSurface = 15
        daemon.restoring = 2
        daemon.terminals = ["term_a": 15]
        channels.restoreLink()
        session.reconnect()
        try await waitUntil { session.isAttached }
        #expect(session.surface == 15)
        #expect(!events.contains(.exited(code: 0)))
    }

    /// Live check: right after a Mac app restart the daemon answered
    /// terminal_not_found once for a terminal that was there; it is retried.
    @Test func aTerminalMissingForAMomentIsRetried() async throws {
        let daemon = FakeTerminalDaemon()
        daemon.terminals = ["term_a": 7]
        let channels = ChannelLog()
        let session = session(daemon, channels)
        var events: [TerminalSessionEvent] = []
        session.start { events.append($0) }
        try await waitUntil { session.isAttached }
        try await linkDrops(channels, under: session, reason: "Mac app restarted")
        daemon.missing = 1
        channels.restoreLink()
        session.reconnect()
        try await waitUntil { session.isAttached }
        #expect(!events.contains(.exited(code: 0)))
    }

    @Test func aDaemonWithoutResolveStillReattachesByNumber() async throws {
        let daemon = FakeTerminalDaemon()
        let channels = ChannelLog()
        let session = session(daemon, channels)
        session.start { _ in }
        try await waitUntil { session.isAttached }
        try await linkDrops(channels, under: session, reason: "background")
        channels.restoreLink()
        session.reconnect()
        try await waitUntil { session.isAttached }
        #expect(session.surface == 7)
    }
}

/// A daemon channel that can go silent while the link stays up: once muted,
/// its writes vanish (no reply, no output), as an uplink that broke under a
/// live link. Swallowed writes are kept, so a test can count every key that
/// was ever written.
final class MutableChannel: LinkChannel, @unchecked Sendable {
    private let inner: any LinkChannel
    private let lock = NSLock()
    private var muted = false
    private var dropped: [Data] = []
    init(_ inner: any LinkChannel) { self.inner = inner }
    var id: UInt32 { inner.id }
    func mute() { lock.withLock { muted = true } }
    /// Muted for as long as `silent` says so (a link outage that ends).
    func mute(while silent: @escaping @Sendable () -> Bool) { lock.withLock { mutedWhile = silent } }
    private var mutedWhile: (@Sendable () -> Bool)?
    /// Writes wait, in order, until ``release()`` (a stream full of another channel's bytes).
    func hold() { lock.withLock { holding = true } }
    private var holding = false
    private var held: [Data] = []
    var heldCount: Int { lock.withLock { held.count } }
    func release() async throws {
        while let next = lock.withLock({ () -> Data? in
            if held.isEmpty { holding = false; return nil }
            return held.removeFirst()
        }) { try await inner.send(next) }
    }
    /// Writes made while muted (never reached the daemon).
    var swallowed: [Data] { lock.withLock { dropped } }
    func send(_ data: Data) async throws {
        let swallow = lock.withLock { () -> Bool in
            let muted = muted || (mutedWhile?() ?? false)
            if muted { dropped.append(data) }
            return muted
        }
        if swallow { return }
        if lock.withLock({ () -> Bool in
            if holding { held.append(data) }
            return holding
        }) { return }
        try await inner.send(data)
    }
    func receive() async throws -> Data? { try await inner.receive() }
    func close(code: String, reason: String) async { await inner.close(code: code, reason: reason) }
}

/// Leo, 2026-11-21: "i noticed intermittent 30s lag/disconnects on ios app on
/// terminal. we need to be able to sustain stronger connections." A terminal
/// whose daemon channel dies, or goes silent, while the link stays up attaches
/// again by itself, without anyone calling `reconnect()`: at once for a closed
/// channel, and for a silent one within the liveness check's waits (a key
/// unanswered for ``DaemonTerminalSession/livenessSendWait``, or no frame for
/// ``DaemonTerminalSession/livenessQuietWait``, then a ping unanswered for
/// ``DaemonTerminalSession/livenessPingTimeout``). Nothing typed is sent twice
/// and the screen is the Mac's replay, once.
///
/// The sessions run the product's waits on a clock the test moves
/// (``SessionClockDriver``), so the times below are the session's own and the
/// same on a loaded runner as on an idle one. On the wall clock these tests
/// failed whenever the runner was busy (reattach 1839 ms < 1000 and 5194 ms <
/// 5000 on base runs 45081481908 and 45081946888; 8 and 57 kit issues at
/// b2879218 and 026bbd1a, T38), so CI ran them alone. Each test prints a
/// `TERMRECOVER` line with the session-clock time to reattach.
@MainActor @Suite struct TerminalSelfRecoveryTests {
    private static func ms(_ duration: Duration) -> Int {
        Int(duration.components.seconds * 1000 + duration.components.attoseconds / 1_000_000_000_000_000)
    }

    /// A session with the product's liveness waits, on `clock`.
    private func session(_ daemon: FakeTerminalDaemon, _ channels: ChannelLog, clock: LinkTestClock) -> DaemonTerminalSession {
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        return DaemonTerminalSession(surface: 7, clock: clock) {
            let channel = MutableChannel(try await link.openChannel(service: "daemon", args: [:]))
            channels.append(channel)
            return DaemonClient(channel: channel)
        }
    }

    /// Every `send`'s bytes the daemon got, in order.
    private func typed(_ daemon: FakeTerminalDaemon) -> [Data] {
        daemon.recorded.filter { $0["cmd"] as? String == "send" }
            .compactMap { ($0["bytes"] as? String).flatMap { Data(base64Encoded: $0) } }
    }

    private func attaches(_ daemon: FakeTerminalDaemon) -> Int {
        daemon.recorded.filter { $0["cmd"] as? String == "attach-surface" }.count
    }

    private func outputs(_ events: ArraySlice<TerminalSessionEvent>) -> [String] {
        events.compactMap { event -> String? in
            if case .output(let data) = event { return String(decoding: data, as: UTF8.self) }
            return nil
        }
    }

    /// The writes of `key` that vanished into a muted channel.
    private func swallowed(_ key: String, _ channel: MutableChannel) -> Int {
        channel.swallowed.filter { String(decoding: $0, as: UTF8.self).contains(Data(key.utf8).base64EncodedString()) }.count
    }

    /// (i) The daemon closes the attach channel; the link is up.
    @Test(.timeLimit(.minutes(3))) func aClosedChannelReattachesByItself() async throws {
        let clock = LinkTestClock()
        defer { clock.stop() }
        let daemon = FakeTerminalDaemon()
        daemon.afterAttach = nil
        let channels = ChannelLog()
        let session = session(daemon, channels, clock: clock)
        defer { session.stop() }
        var events: [TerminalSessionEvent] = []
        session.start { events.append($0) }
        try await waitUntil("the attach") { session.isAttached }
        session.send(Data("a".utf8))
        try await waitUntil("a typed") { typed(daemon) == [Data("a".utf8)] }

        let mark = events.count
        let start = clock.now
        await channels.last?.close(code: "eof", reason: "daemon channel ended")
        // Nothing moves the session's clock here: only a reattach that waits for nothing comes.
        try await waitUntil("the reattach of a closed channel under a live link") {
            attaches(daemon) == 2 && session.isAttached
        }
        let took = start.duration(to: clock.now)
        print("TERMRECOVER mode=closed session-clock-ms=\(Self.ms(took))")
        #expect(took == .zero, "the reattach waited \(Self.ms(took)) ms of the session's clock")

        // Output intact: one reset, then the Mac's replay, once.
        let after = outputs(events[mark...])
        #expect(after.first == "\u{1B}c")
        #expect(after.filter { $0 == "hello\r\n$ " }.count == 1)
        // Typing works on the new channel, and nothing was typed twice: a key sent again would
        // be written before `b`, which goes after the reattach on the same channel.
        session.send(Data("b".utf8))
        try await waitUntil("b typed") { typed(daemon).last == Data("b".utf8) }
        #expect(typed(daemon) == [Data("a".utf8), Data("b".utf8)])
    }

    /// A channel the Mac closes right after each attach, again and again: an attach is no proof
    /// the channel holds, so each drop of one that never held waits the backoff's next delay, and
    /// past its end the session gives up. Before, every attach cleared the count and the session
    /// reattached every 250 ms for ever (the second drop's delay, again and again). A caller's
    /// `reconnect` (a key, Retry, a new link) starts over: its channel's drop goes at once.
    @Test(.timeLimit(.minutes(1))) func aChannelThatDropsRightAfterEachAttachBacksOffAndGivesUp() async throws {
        let clock = LinkTestClock()
        defer { clock.stop() }
        let daemon = FakeTerminalDaemon()
        daemon.afterAttach = nil
        let channels = ChannelLog()
        let session = session(daemon, channels, clock: clock)
        defer { session.stop() }
        // Delays apart from the liveness check's tick, so a sleep on the clock names its waiter.
        session.reattachBackoff = [1, 2, 4]
        session.start { _ in }
        try await waitUntil("the attach") { session.isAttached }

        // The first drop reattaches at once.
        await channels.last?.close(code: "eof", reason: "daemon channel ended")
        try await waitUntil("the first reattach") { attaches(daemon) == 2 && session.isAttached }
        // The clock never moves while a channel is attached: each one drops before it held.
        for (index, delay) in session.reattachBackoff.enumerated() {
            await channels.last?.close(code: "eof", reason: "daemon channel ended")
            let due = clock.now.advanced(by: .seconds(delay))
            try await waitUntil("quick drop \(index + 2) waits \(delay) s") { clock.isSleeping(until: due) }
            #expect(attaches(daemon) == index + 2, "reattached before the backoff's delay")
            clock.advance(by: .seconds(delay))
            try await waitUntil("reattach \(index + 3)") { attaches(daemon) == index + 3 && session.isAttached }
        }
        // Past the backoff's end: the session gives up and says so.
        await channels.last?.close(code: "eof", reason: "daemon channel ended")
        try await waitUntil("the session gives up") {
            if case .failed = session.connectionState { true } else { false }
        }
        #expect(attaches(daemon) == session.reattachBackoff.count + 2)

        // The person's Retry starts over: it attaches, and its channel's first drop goes at once.
        session.reconnect()
        try await waitUntil("the person's reattach") { session.isAttached }
        let attached = attaches(daemon)
        await channels.last?.close(code: "eof", reason: "daemon channel ended")
        try await waitUntil("a reattach at once") { attaches(daemon) == attached + 1 && session.isAttached }
    }

    /// A channel that held ``DaemonTerminalSession/attachHeldAfter`` proved the link: its drop
    /// reattaches at once, after earlier quick drops too.
    @Test(.timeLimit(.minutes(1))) func aChannelThatHeldReattachesAtOnceAfterQuickDrops() async throws {
        let clock = LinkTestClock()
        defer { clock.stop() }
        let daemon = FakeTerminalDaemon()
        daemon.afterAttach = nil
        let channels = ChannelLog()
        let session = session(daemon, channels, clock: clock)
        defer { session.stop() }
        session.reattachBackoff = [1, 2, 4]
        session.start { _ in }
        try await waitUntil("the attach") { session.isAttached }
        await channels.last?.close(code: "eof", reason: "daemon channel ended")
        try await waitUntil("the first reattach") { attaches(daemon) == 2 && session.isAttached }
        await channels.last?.close(code: "eof", reason: "daemon channel ended")
        let due = clock.now.advanced(by: .seconds(1))
        try await waitUntil("the quick drop waits") { clock.isSleeping(until: due) }
        clock.advance(by: .seconds(1))
        try await waitUntil("the second reattach") { attaches(daemon) == 3 && session.isAttached }

        // This one holds (the liveness check pings the quiet channel; the Mac answers).
        try await SessionClockDriver(clock: clock, session: session).run(for: DaemonTerminalSession.attachHeldAfter)
        #expect(session.isAttached)
        await channels.last?.close(code: "eof", reason: "daemon channel ended")
        try await waitUntil("a reattach at once") { attaches(daemon) == 4 && session.isAttached }
    }

    /// (ii) The attach channel goes silent (its writes vanish) with a key on
    /// its way; the link is up.
    @Test(.timeLimit(.minutes(3))) func aSilentChannelWithAKeyOnItsWayReattachesByItself() async throws {
        let clock = LinkTestClock()
        defer { clock.stop() }
        let daemon = FakeTerminalDaemon()
        daemon.afterAttach = nil
        let channels = ChannelLog()
        let session = session(daemon, channels, clock: clock)
        // The key's own request deadline runs on the wall clock; the liveness check is what
        // this test watches, so the deadline stays past the test.
        session.inputRequestDeadline = .seconds(3600)
        defer { session.stop() }
        var events: [TerminalSessionEvent] = []
        session.start { events.append($0) }
        try await waitUntil("the attach") { session.isAttached }
        session.send(Data("a".utf8))
        try await waitUntil("a typed") { typed(daemon) == [Data("a".utf8)] }

        let dead = try #require(channels.last as? MutableChannel)
        dead.mute()
        let mark = events.count
        session.send(Data("x".utf8))
        // The key is in the silent channel before the session's time moves.
        try await waitUntil("x written into the silent channel") { swallowed("x", dead) == 1 }
        let driver = SessionClockDriver(clock: clock, session: session, pingsAnswer: { false })
        let took = try await driver.run("the reattach of a silent channel under a live link") {
            attaches(daemon) >= 2 && session.isAttached
        }
        print("TERMRECOVER mode=silent-send session-clock-ms=\(Self.ms(took))")
        // The check sees the key unanswered for the send wait at one of its looks, then its ping
        // goes unanswered for the ping timeout.
        let least = session.livenessSendWait + session.livenessPingTimeout
        let most = least + DaemonTerminalSession.livenessTick
        #expect(took >= least && took <= most,
                "reattach took \(Self.ms(took)) ms of the session's clock, not \(Self.ms(least))-\(Self.ms(most))")
        #expect(outputs(events[mark...]).filter { $0 == "hello\r\n$ " }.count == 1)

        // The key written into the silent channel may have been typed: never sent again. A key
        // sent again would be written before `b`, on the same channel.
        session.send(Data("b".utf8))
        try await waitUntil("b typed") { typed(daemon).last == Data("b".utf8) }
        let deliveredX = typed(daemon).filter { $0 == Data("x".utf8) }.count
        #expect(swallowed("x", dead) + deliveredX == 1, "x was written \(swallowed("x", dead) + deliveredX) times")
        #expect(typed(daemon) == [Data("a".utf8), Data("b".utf8)])
    }

    /// (ii, idle) The attach channel goes silent with nothing typed; the link is up.
    @Test(.timeLimit(.minutes(3))) func aSilentIdleChannelReattachesByItself() async throws {
        let clock = LinkTestClock()
        defer { clock.stop() }
        let daemon = FakeTerminalDaemon()
        daemon.afterAttach = nil
        let channels = ChannelLog()
        let session = session(daemon, channels, clock: clock)
        defer { session.stop() }
        session.start { _ in }
        try await waitUntil("the attach") { session.isAttached }

        let dead = try #require(channels.last as? MutableChannel)
        dead.mute()
        let driver = SessionClockDriver(clock: clock, session: session, pingsAnswer: { false })
        let took = try await driver.run("the reattach of a silent idle channel under a live link") {
            attaches(daemon) >= 2 && session.isAttached
        }
        print("TERMRECOVER mode=silent-idle session-clock-ms=\(Self.ms(took))")
        // No frame for the quiet wait (counted from the check's first look, which sees the
        // attach's replay), then a ping unanswered for the ping timeout.
        let least = session.livenessQuietWait + session.livenessPingTimeout
        let most = least + DaemonTerminalSession.livenessTick
        #expect(took >= least && took <= most,
                "reattach took \(Self.ms(took)) ms of the session's clock, not \(Self.ms(least))-\(Self.ms(most))")
        #expect(typed(daemon).isEmpty)
    }

    /// A healthy idle terminal is never torn down by its own liveness check: the check pings the
    /// quiet channel, the Mac answers, and the channel stays.
    @Test(.timeLimit(.minutes(3))) func aHealthyQuietChannelStaysAttached() async throws {
        let clock = LinkTestClock()
        defer { clock.stop() }
        let daemon = FakeTerminalDaemon()
        daemon.afterAttach = nil
        let channels = ChannelLog()
        let session = session(daemon, channels, clock: clock)
        defer { session.stop() }
        session.start { _ in }
        try await waitUntil("the attach") { session.isAttached }
        let pings = { daemon.recorded.filter { $0["cmd"] as? String == "ping" }.count }
        // Twice the quiet wait: the check pings at least once and waits for each answer.
        try await SessionClockDriver(clock: clock, session: session).run(for: session.livenessQuietWait * 2)
        #expect(pings() >= 1, "the liveness check never pinged a channel quiet for \(session.livenessQuietWait * 2)")
        #expect(session.isAttached)
        #expect(session.livenessArmed)
        #expect(attaches(daemon) == 1)
    }
}
