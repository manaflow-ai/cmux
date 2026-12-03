#if os(iOS)
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// cmux#69229: on send, the bubble jumped up, then dropped into the chat. The Mac's echo of the
/// prompt went into the transcript on one layout pass (the rows above jumped up by the new rows'
/// height at once) while the keyboard and the composer slid down on their own animation. The
/// send glide (`ChatSendSettle`) was in the tree but never ran: the store never noted the sent
/// prompt (`justSentRowKey` was always nil) and the transcript controller never took the sent
/// rows (`sentRowsArrived` was unset). Each check records every offset the transcript is set to
/// as the echo goes in: the rows must glide up once, never jump to the end or move back down.
@MainActor
@Suite(.serialized) struct SendGlideTests {
    final class Recorder: AgentSessionSource {
        let summary = AgentSessionSummary(id: "s", name: "S", harness: "codex", agentName: "Codex", cwd: "~", workspaceTitle: "w", macName: "m")
        var sent: [AgentClientIntent] = []
        func events() -> AsyncStream<AgentSessionEvent> { AsyncStream { _ in } }
        func send(_ intent: AgentClientIntent) { sent.append(intent) }
    }

    static func promptID(_ source: Recorder) throws -> String {
        guard case .prompt(_, _, _, let id, _)? = source.sent.last else { throw CancellationError() }
        return id
    }

    /// The Mac's echo of a sent prompt, as live events (a `.batch` is replayed history).
    static func echo(_ store: AgentChatStore, _ text: String, promptID: String, turnID: String) {
        store.apply(.userMessage(text: text, promptId: promptID, turnId: turnID, attachments: [], at: SmoothChatTests.at))
        store.apply(.turnStarted(turnId: turnID, at: SmoothChatTests.at))
    }

    // MARK: The store

    @Test func theEchoedTurnOfAPromptSentHereIsTheJustSentOne() throws {
        let source = Recorder()
        let store = AgentChatStore(source: source)
        store.nextFrame = nil
        store.apply(.batch(SmoothChatTests.turn(0)))
        #expect(store.justSentRowKey() == nil)
        store.send(prompt: "hello")
        // Not shown yet: the Mac has not opened its turn.
        #expect(store.justSentRowKey() == nil)
        Self.echo(store, "hello", promptID: try Self.promptID(source), turnID: "t-new")
        #expect(store.justSentRowKey() == "t-new")
        // Past the window, a late echo's rows go in as any live row.
        #expect(store.justSentRowKey(now: ProcessInfo.processInfo.systemUptime + AgentChatStore.justSentWindow + 1) == nil)
    }

    @Test func aPromptSentFromElsewhereIsNotTheJustSentOne() throws {
        let source = Recorder()
        let store = AgentChatStore(source: source)
        store.nextFrame = nil
        store.send(prompt: "from the phone")
        // The Mac (or another device) starts a turn of its own first.
        Self.echo(store, "from the Mac", promptID: "other", turnID: "t-mac")
        #expect(store.justSentRowKey() == nil)
    }

    /// A send the Mac never takes (offline, or refused: `promptNotSent`) opens no turn: nothing is
    /// drawn as sent, nothing is noted as just sent, and the draft comes back.
    @Test func aSendThatIsNotSentNeverLooksSent() throws {
        let source = Recorder()
        let store = AgentChatStore(source: source)
        store.nextFrame = nil
        store.apply(.batch(SmoothChatTests.turn(0)))
        let turns = store.turns.count
        store.send(prompt: "while offline")
        store.apply(.promptNotSent(text: "while offline", attachments: [], promptID: try Self.promptID(source),
                                   reason: "Mac offline. Not sent."))
        #expect(store.turns.count == turns)
        #expect(store.justSentRowKey() == nil)
        #expect(store.returnedDraft?.text == "while offline")
    }

    // MARK: The transcript

    @MainActor
    struct Transcript {
        let store: AgentChatStore
        let source: Recorder
        let controller: ChatTranscriptController
        let scroll: UIScrollView
        let window: UIWindow
        var bottomY: CGFloat { scroll.contentSize.height + scroll.contentInset.bottom - scroll.bounds.height }

        /// Frames for `seconds`. Each awaits, so the main actor runs what was queued on it: the
        /// list reloads from a main-actor task its observation queues (a nested run loop never
        /// yields the actor, so the echo never went in).
        func settle(_ seconds: TimeInterval) async {
            let end = Date().addingTimeInterval(seconds)
            repeat {
                try? await Task.sleep(for: .milliseconds(16))
                controller.view.layoutIfNeeded()
                CATransaction.flush()
            } while Date() < end
        }

        /// What the glide did (`ChatSendTrace`), for a failure's message.
        var trace: String {
            #if DEBUG
            ChatSendTrace.lines.joined(separator: " | ")
            #else
            ""
            #endif
        }
    }

    /// A chat a few screens tall, resting on its newest turn.
    func transcript() async throws -> Transcript {
        let source = Recorder()
        let store = AgentChatStore(source: source)
        store.nextFrame = nil
        store.apply(.batch((0..<12).flatMap { SmoothChatTests.turn($0) }))
        let controller = ChatTranscriptController(
            placement: .owned, surface: AgentChatSurface(), store: store,
            empty: AnyView(EmptyView()), dock: AnyView(Color.clear.frame(height: 96)), jump: nil
        )
        controller.reducesMotion = { false }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        let scroll = try #require(controller.view.subviews.lazy.compactMap { $0 as? ChatTranscriptCollectionView }.first)
        let transcript = Transcript(store: store, source: source, controller: controller, scroll: scroll, window: window)
        for _ in 0 ..< 100 where scroll.contentSize.height < 2 * scroll.bounds.height {
            await transcript.settle(0.02)
        }
        try #require(scroll.contentSize.height >= 2 * scroll.bounds.height, "content measured \(scroll.contentSize.height)")
        // The rows the open measured settle before the send.
        await transcript.settle(0.4)
        #expect(abs(scroll.contentOffset.y - transcript.bottomY) < 1, "rests on the newest turn")
        return transcript
    }

    /// Every offset the transcript is set to from `start` until the glide is over.
    func record(_ transcript: Transcript, during start: () async throws -> Void) async rethrows -> [CGFloat] {
        var offsets: [CGFloat] = []
        let observation = transcript.scroll.observe(\.contentOffset, options: [.new]) { _, change in
            MainActor.assumeIsolated { if let y = change.newValue?.y { offsets.append(y) } }
        }
        defer { observation.invalidate() }
        try await start()
        await transcript.settle(1.0)
        return offsets
    }

    @Test func aSentMessageGlidesInOnceWithNoJump() async throws {
        let transcript = try await transcript()
        defer { transcript.window.isHidden = true }
        let before = transcript.scroll.contentOffset.y
        var glided = false
        let offsets = try await record(transcript) {
            transcript.store.send(prompt: "What is in the README?")
            Self.echo(transcript.store, "What is in the README?", promptID: try Self.promptID(transcript.source), turnID: "t-sent")
            // The layout pass that puts the rows in, then the glide's frames.
            for _ in 0 ..< 10 {
                await transcript.settle(0.016)
                glided = glided || transcript.controller.isSettlingSend
            }
        }
        let after = transcript.scroll.contentOffset.y
        let travel = after - before
        try #require(travel > 30, "the sent rows went in under the newest turn: travel \(travel), trace: \(transcript.trace)")
        #expect(glided, "the send glide ran: \(transcript.trace)")
        #expect(abs(after - transcript.bottomY) < 1, "ends on the newest turn")
        #expect(!transcript.controller.isSettlingSend, "the glide ended")
        // No jump: the first offset with the rows in is not already the end (it went most of
        // the way on one frame), and the rows reach it over several frames.
        let moving = offsets.filter { abs($0 - before) > 0.5 }
        let first = try #require(moving.first, "the transcript moved: \(offsets)")
        #expect(first - before < travel * 0.5, "no jump to the end on the rows' first layout: first \(first), from \(before) to \(after)")
        #expect(Set(moving.map { Int($0.rounded()) }).count >= 4, "glides over frames: \(moving)")
        // Once, upward: never past the end and never back down (the reported up, then down).
        var highest = before
        for y in offsets {
            #expect(y <= after + 0.5, "never past where it rests: \(y) > \(after) in \(offsets)")
            #expect(y >= highest - 0.5, "never back down: \(y) after \(highest) in \(offsets)")
            highest = max(highest, y)
        }
    }

    /// A send that is not sent (offline, or refused) draws nothing and never glides: the transcript
    /// stays where it was.
    @Test func aSendThatIsNotSentDrawsNothing() async throws {
        let transcript = try await transcript()
        defer { transcript.window.isHidden = true }
        let before = transcript.scroll.contentOffset.y
        var glided = false
        let offsets = try await record(transcript) {
            transcript.store.send(prompt: "Not this one")
            transcript.store.apply(.promptNotSent(text: "Not this one", attachments: [],
                                                  promptID: try Self.promptID(transcript.source), reason: "Mac offline. Not sent."))
            for _ in 0 ..< 10 {
                await transcript.settle(0.016)
                glided = glided || transcript.controller.isSettlingSend
            }
        }
        #expect(!glided, "nothing glided: \(transcript.trace)")
        #expect(offsets.allSatisfy { abs($0 - before) < 1 }, "the transcript never moved: \(offsets)")
    }

    /// Reduce Motion: the rows go in at once, no glide.
    @Test func reduceMotionDrawsTheSentRowsInPlace() async throws {
        let transcript = try await transcript()
        defer { transcript.window.isHidden = true }
        transcript.controller.reducesMotion = { true }
        let before = transcript.scroll.contentOffset.y
        var glided = false
        _ = try await record(transcript) {
            transcript.store.send(prompt: "Thanks")
            Self.echo(transcript.store, "Thanks", promptID: try Self.promptID(transcript.source), turnID: "t-sent")
            for _ in 0 ..< 10 {
                await transcript.settle(0.016)
                glided = glided || transcript.controller.isSettlingSend
            }
        }
        #expect(!glided)
        // The rows went in (the offset moved up to them), at once.
        #expect(transcript.scroll.contentOffset.y - before > 30, "the sent rows went in: \(before) -> \(transcript.scroll.contentOffset.y)")
        #expect(abs(transcript.scroll.contentOffset.y - transcript.bottomY) < 1)
    }
}
#endif
