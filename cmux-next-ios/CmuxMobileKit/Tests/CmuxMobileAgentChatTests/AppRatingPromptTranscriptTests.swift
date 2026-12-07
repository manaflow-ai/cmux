// test-category: guard why=ensures inline App Store rating prompt attaches only to live calm completed GUI responses and clears cleanly on dismissal or next prompt
import Foundation
import Testing
@testable import CmuxMobileAgentChat
@testable import CmuxMobileModel

@MainActor
@Suite(.serialized)
struct AppRatingPromptTranscriptTests {
    private static let day: TimeInterval = 86_400
    private static let base = Date(timeIntervalSince1970: 1_796_100_000)

    private func makeRatingStore(now: @escaping @MainActor () -> Date, mode: AppRatingPromptMode = .auto) -> AppRatingPromptStore {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "cmux-chat-rating-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
            .appending(path: "state.json")
        return AppRatingPromptStore(url: url, policy: .standard, clock: now, mode: { mode })
    }

    private func runLiveTurn(
        on store: AgentChatStore,
        id: String,
        prompt: String = "Fix the reconnect delay on cellular handoff.",
        answer: String = "Updated the dialer to redial immediately on path change and added jitter to the backoff.",
        status: AgentTurn.Status = .completed,
        errorText: String? = nil,
        at: Date = base
    ) {
        store.apply(.userMessage(text: prompt, promptId: "p-\(id)", turnId: id, attachments: [], at: at))
        store.apply(.turnStarted(turnId: id, at: at))
        if !answer.isEmpty {
            store.apply(.update(.agentMessageChunk(text: answer, messageId: "m-\(id)")))
        }
        store.apply(.turnResult(turnId: id, status: status, errorText: errorText, at: at.addingTimeInterval(4)))
    }

    private func ratingRow(in built: [ChatTurnRows]) -> AppRatingPromptRow? {
        for case .ratingPrompt(let prompt) in built.flatMap(\.rows).map(\.kind) {
            return prompt
        }
        return nil
    }

    @Test func replayedHistoryNeverTriggersRatingPrompt() {
        let now = Self.base.addingTimeInterval(10 * Self.day)
        let rating = makeRatingStore(now: { now }, mode: .always)
        let source = PromptResendTests.Recorder()
        let store = AgentChatStore(source: source, ratingPromptStore: rating)

        store.apply(.batch([
            .userMessage(text: "Summarize the diff.", promptId: "p1", turnId: "t1", attachments: [], at: now),
            .turnStarted(turnId: "t1", at: now),
            .update(.agentMessageChunk(text: "Here is a full summary of every file changed in this pull request.", messageId: "m1")),
            .turnResult(turnId: "t1", status: .completed, errorText: nil, at: now.addingTimeInterval(3)),
        ]))

        #expect(rating.activePrompt == nil)
        #expect(rating.state.qualifyingResponseCount == 0)
        let rows = ChatTranscriptBuilder(diffs: ChatDiffCache()).build(
            turns: store.turns,
            pendingPermission: nil,
            askOpen: false,
            permissionBarHidden: false,
            ratingPrompt: rating.activePrompt(forSession: store.summary.id).map(AppRatingPromptRow.init)
        )
        #expect(ratingRow(in: rows) == nil)
    }

    @Test func liveCompletedResponseAttachesRatingPromptAfterActionRowAndClearsOnNextPrompt() throws {
        var now = Self.base
        let rating = makeRatingStore(now: { now }, mode: .auto)
        rating.noteAppSeen()
        now = Self.base.addingTimeInterval(5 * Self.day)

        let source = PromptResendTests.Recorder()
        let store = AgentChatStore(source: source, ratingPromptStore: rating)

        for i in 1...4 {
            runLiveTurn(on: store, id: "t\(i)", at: now)
            #expect(rating.activePrompt == nil)
        }

        // 5th live completed response qualifies and attaches inline after the action row.
        runLiveTurn(on: store, id: "t5", at: now)
        let active = try #require(rating.activePrompt)
        #expect(active == .init(sessionID: store.summary.id, turnID: "t5", phase: .asking))

        let builder = ChatTranscriptBuilder(diffs: ChatDiffCache())
        let rows = builder.build(
            turns: store.turns,
            pendingPermission: nil,
            askOpen: false,
            permissionBarHidden: false,
            ratingPrompt: rating.activePrompt(forSession: store.summary.id).map(AppRatingPromptRow.init)
        )
        let lastKinds = try #require(rows.last?.rows.map(\.kind))
        let actionsIndex = try #require(lastKinds.firstIndex { if case .actions = $0 { true } else { false } })
        let ratingIndex = try #require(lastKinds.firstIndex { if case .ratingPrompt = $0 { true } else { false } })
        #expect(ratingIndex == actionsIndex + 1)

        // Subagent transcripts never draw a rating prompt even if one is active.
        let subagentRows = ChatTranscriptBuilder(diffs: ChatDiffCache(), mode: .subagent).build(
            turns: store.turns,
            pendingPermission: nil,
            askOpen: false,
            permissionBarHidden: false,
            ratingPrompt: AppRatingPromptRow(active)
        )
        #expect(ratingRow(in: subagentRows) == nil)

        // Sending a new prompt supersedes and clears the inline rating prompt cleanly.
        store.apply(.userMessage(text: "Now add tests for this.", promptId: "p-t6", turnId: "t6", attachments: [], at: now.addingTimeInterval(10)))
        #expect(rating.activePrompt == nil)
        let afterNext = builder.build(
            turns: store.turns,
            pendingPermission: nil,
            askOpen: false,
            permissionBarHidden: false,
            ratingPrompt: rating.activePrompt(forSession: store.summary.id).map(AppRatingPromptRow.init)
        )
        #expect(ratingRow(in: afterNext) == nil)
    }

    @Test func failedCancelledNextStepAndOffScreenTurnsDoNotInterruptWithRatingPrompt() {
        let now = Self.base.addingTimeInterval(10 * Self.day)
        let rating = makeRatingStore(now: { now }, mode: .always)
        let source = PromptResendTests.Recorder()
        let store = AgentChatStore(source: source, ratingPromptStore: rating)

        // Failed turn -> never prompts.
        runLiveTurn(on: store, id: "t-fail", status: .failed, errorText: "rate limited", at: now)
        #expect(rating.activePrompt == nil)

        // Cancelled turn -> never prompts.
        runLiveTurn(on: store, id: "t-cancel", status: .cancelled, at: now)
        #expect(rating.activePrompt == nil)

        // Turn with an active NextStepAsk card -> counts response, does NOT compete visually with the ask card.
        runLiveTurn(
            on: store,
            id: "t-ask",
            answer: "Done with the refactor.\n\n[taste] Which icon should we use?\n- Folder\n- Stack",
            at: now
        )
        #expect(rating.activePrompt == nil)
        #expect(rating.state.qualifyingResponseCount == 1)

        // Off-screen cached tab (`boundsMemoryOffScreen` with no live viewer) -> counts, doesn't waste cooldown.
        store.boundsMemoryOffScreen()
        runLiveTurn(on: store, id: "t-offscreen", at: now)
        #expect(rating.activePrompt == nil)
        #expect(rating.state.qualifyingResponseCount == 2)

        // Once the tab has an active viewer, the next calm live response shows the inline prompt.
        final class ViewerToken {}
        let viewer = ViewerToken()
        store.shown(by: viewer)
        runLiveTurn(on: store, id: "t-visible", at: now)
        #expect(rating.activePrompt?.turnID == "t-visible")
        _ = viewer
    }
}
