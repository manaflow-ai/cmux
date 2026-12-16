import CmuxConversationCore
import CmuxMobileTransport
import Foundation
import os
import Testing
@testable import CmuxMobileChief

/// A Chief conversation on screen is also read on a second channel (the link's chat lane), and
/// what the two channels bring is applied once, in order, without reading the conversation again.
/// The order's rules and their oracle test are the Rust `ChiefOrder`'s (cmux-mobile-link-ffi
/// `chief_order.rs`); here: the backend's glue over two channels, with ``TestOrder`` in its place
/// (the kit's Mac tests build without the Rust library).
@Suite struct ChiefShownChannelTests {
    /// A channel the test writes lines into; what the backend sends is answered by `responder`.
    final class PushChannel: LinkChannel, @unchecked Sendable {
        let id: UInt32
        private let responder: @Sendable (Data) -> [Data]
        private let inbox: AsyncStream<Data>
        private let continuation: AsyncStream<Data>.Continuation
        private var iterator: AsyncStream<Data>.AsyncIterator
        private let state = OSAllocatedUnfairLock(initialState: (commands: [String](), closed: false))

        init(id: UInt32, responder: @escaping @Sendable (Data) -> [Data]) {
            self.id = id
            self.responder = responder
            (inbox, continuation) = AsyncStream.makeStream()
            iterator = inbox.makeAsyncIterator()
        }

        var commands: [String] { state.withLock { $0.commands } }
        var isClosed: Bool { state.withLock { $0.closed } }

        func push(_ line: Data) { continuation.yield(line) }

        func send(_ data: Data) async throws {
            if let cmd = (try? JSONSerialization.jsonObject(with: data.dropLast()) as? [String: Any])?["cmd"] as? String {
                state.withLock { $0.commands.append(cmd) }
            }
            for reply in responder(data) { continuation.yield(reply) }
        }

        func receive() async throws -> Data? { await iterator.next() }

        func close(code: String, reason: String) async {
            state.withLock { $0.closed = true }
            continuation.finish()
        }
    }

    /// The Rust `ChiefOrder`'s rules, for the glue's tests.
    final class TestOrder: ChiefEventOrdering, @unchecked Sendable {
        private let held = OSAllocatedUnfairLock(initialState: Set<UInt64>())
        let holdLimitMs: UInt64

        init(holdLimitMs: UInt64 = 5_000) { self.holdLimitMs = holdLimitMs }

        func offer(cursor: UInt64, shown: Bool, rev: UInt64, nowMs: UInt64) -> ChiefOrderStep {
            if rev <= cursor { return .drop }
            if rev == cursor + 1 { return .apply }
            guard shown else { return .resync }
            held.withLock { _ = $0.insert(rev) }
            return .hold
        }

        func next(cursor: UInt64, nowMs: UInt64) -> UInt64? {
            held.withLock { held in
                held = held.filter { $0 > cursor }
                return held.remove(cursor + 1)
            }
        }

        func overdue(cursor: UInt64, nowMs: UInt64) -> Bool { false }
    }

    struct Rig {
        let daemon = FakeDaemon()
        let kept: PushChannel
        let shown: PushChannel
        let backend: ChiefDaemonBackend
        let opens = OSAllocatedUnfairLock(initialState: 0)

        init() {
            let daemon = daemon
            // The kept channel's replies only: the test pushes the events itself.
            let kept = PushChannel(id: 1) { request in daemon.respond(request).filter { !Rig.isEvent($0) } }
            let shown = PushChannel(id: 2) { request in daemon.respond(request).filter { !Rig.isEvent($0) } }
            self.kept = kept
            self.shown = shown
            let opens = opens
            backend = ChiefDaemonBackend(
                client: DaemonClient(channel: kept), conversationID: "conv_chief",
                shown: ChiefShownChannel(order: { TestOrder() }) {
                    opens.withLock { $0 += 1 }
                    return DaemonClient(channel: shown)
                })
        }

        static func isEvent(_ line: Data) -> Bool {
            (try? JSONSerialization.jsonObject(with: line.dropLast()) as? [String: Any])?["event"] != nil
        }

        /// `count` messages from Chief as the daemon's change events, revs in order.
        func changes(_ count: Int) -> [Data] {
            for index in 1...count { daemon.queueChiefMessage("m\(index)", deliverOn: "conversation-typing") }
            let ask = Data(#"{"id":"drain","cmd":"conversation-typing","conversation":"conv_chief","on":false}"#.utf8) + Data([0x0A])
            return daemon.respond(ask).filter(Rig.isEvent)
        }
    }

    /// Waits for `condition`. `hangGuard` only catches a change that never comes: two seconds of wall clock ran
    /// out in the whole kit's run on a loaded Mac (pr pipeline / ios, 2026-12-16).
    private func eventually(hangGuard: Duration = .seconds(60), _ condition: @Sendable () -> Bool) async -> Bool {
        let end = ContinuousClock.now + hangGuard // test: a hang guard, not a time the change is expected to take
        while !condition(), ContinuousClock.now < end {
            try? await Task.sleep(for: .milliseconds(10)) // test: the poll interval of a hang-guarded wait
        }
        return condition()
    }

    /// Until the backend has taken the shown channel as its own: its `subscribe` went out before its
    /// answer came back and the channel became the one sends go on, so a send right after seeing the
    /// `subscribe` could still go on the kept channel (jobs 153721774605, 153653478660, 153550348853).
    private func showing(_ rig: Rig, hangGuard: Duration = .seconds(60)) async -> Bool {
        let end = ContinuousClock.now + hangGuard // test: a hang guard, not a time the answer is expected to take
        while ContinuousClock.now < end {
            if await rig.backend.core.showing { return true }
            await Task.yield()
        }
        return await rig.backend.core.showing
    }

    /// The next `count` messages' texts, and whether the store was told to read again meanwhile.
    private func texts(_ count: Int, from events: inout AsyncStream<ConversationBackendEvent>.AsyncIterator) async -> (texts: [String], readAgain: Bool) {
        var texts: [String] = []
        var readAgain = false
        while texts.count < count, let event = await events.next() {
            switch event {
            case .message(let message, _): texts.append(message.text)
            case .connected: readAgain = true
            default: break
            }
        }
        return (texts, readAgain)
    }

    @Test func onScreenTheConversationIsAlsoReadOnTheShownChannelAndNothingIsReadAgain() async throws {
        let rig = Rig()
        var events = rig.backend.events().makeAsyncIterator()
        guard case .connected? = await events.next() else {
            Issue.record("expected connected first")
            return
        }
        rig.backend.setOnScreen(true)
        #expect(await eventually { rig.shown.commands == ["subscribe"] }, "the shown channel subscribes when the conversation comes on screen")

        let changes = rig.changes(6)
        // 2 is still in flight on the kept channel when the shown one brings 3 and 4.
        rig.kept.push(changes[0])
        rig.shown.push(changes[2])
        rig.shown.push(changes[3])
        rig.kept.push(changes[1])
        // From here the shown channel leads; the kept channel's copies come late.
        rig.shown.push(changes[4])
        rig.kept.push(changes[2])
        rig.kept.push(changes[3])
        rig.kept.push(changes[4])
        rig.shown.push(changes[5])

        let heard = await texts(6, from: &events)
        #expect(heard.texts == ["m1", "m2", "m3", "m4", "m5", "m6"])
        #expect(!heard.readAgain, "a handover never reads the conversation again")
        #expect(rig.daemon.commands.filter { $0 == "conversation-snapshot" }.count == 1)
        rig.backend.close()
    }

    @Test func leavingTheScreenClosesTheShownChannelAndTheKeptOneGoesOn() async throws {
        let rig = Rig()
        var events = rig.backend.events().makeAsyncIterator()
        _ = await events.next()
        rig.backend.setOnScreen(true)
        #expect(await eventually { rig.shown.commands == ["subscribe"] })
        let changes = rig.changes(3)
        rig.shown.push(changes[0])
        rig.backend.setOnScreen(false)
        #expect(await eventually { rig.shown.isClosed }, "the shown channel is closed when the conversation leaves the screen")
        rig.kept.push(changes[0])
        rig.kept.push(changes[1])
        rig.kept.push(changes[2])
        let heard = await texts(3, from: &events)
        #expect(heard.texts == ["m1", "m2", "m3"])
        #expect(!heard.readAgain)
        #expect(rig.opens.withLock { $0 } == 1)
        rig.backend.close()
    }

    @Test func whatThePersonSendsGoesOnTheShownChannelWhileOnScreen() async throws {
        let rig = Rig()
        var events = rig.backend.events().makeAsyncIterator()
        _ = await events.next()
        _ = try await rig.backend.send(ConversationOutgoingDraft(clientMessageID: "c-1", text: "before", replyToID: nil, attachmentIDs: []))
        #expect(rig.kept.commands.filter { $0 == "conversation-op" }.count == 1)

        rig.backend.setOnScreen(true)
        #expect(await eventually { rig.shown.commands == ["subscribe"] })
        #expect(await showing(rig), "the shown channel became the one sends go on")
        _ = try await rig.backend.send(ConversationOutgoingDraft(clientMessageID: "c-2", text: "shown", replyToID: nil, attachmentIDs: []))
        #expect(rig.shown.commands == ["subscribe", "conversation-op"])
        #expect(rig.kept.commands.filter { $0 == "conversation-op" }.count == 1)
        // Pages stay on the kept channel.
        _ = try await rig.backend.history(beforeSeq: 2, limit: 10)
        #expect(!rig.shown.commands.contains("conversation-history"))
        rig.backend.close()
    }

    @Test func withoutAShownChannelNothingSecondIsOpened() async throws {
        let daemon = FakeDaemon()
        let kept = PushChannel(id: 1) { daemon.respond($0) }
        let backend = ChiefDaemonBackend(client: DaemonClient(channel: kept), conversationID: "conv_chief")
        var events = backend.events().makeAsyncIterator()
        _ = await events.next()
        backend.setOnScreen(true)
        daemon.queueChiefMessage("only")
        await backend.setTyping(true)
        var heard = false
        while !heard, let event = await events.next() {
            if case .message(let message, _) = event, message.text == "only" { heard = true }
        }
        #expect(daemon.commands.filter { $0 == "subscribe" }.count == 1)
        backend.close()
    }
}
