import CmuxAgentQuestion
import Foundation
import Testing
@testable import CmuxHomeCore

/// What a Chief's avatar in the list reads from its row (relayed by Chief, 2026-11-03: "per-state
/// animations like the Codex status dot: thinking, tool running, waiting on you, done"): whether its
/// running turn is in a tool, and whether it asked the person something still open.
@MainActor @Suite struct ChiefAvatarStateTests {
    let me = ParticipantID("user_me")
    let chief = ParticipantID("agent_chief")
    let conv = ConversationID("conv_a")

    private func activity(_ store: HomeStore, _ line: String) {
        store.handle(.live(.snapshot(conversation: conv, runs: [
            HomeLiveRunSnapshot(author: chief, run: "run_1", steps: [],
                                activity: HomeLiveActivity(line: line, since: Date(timeIntervalSince1970: 0))),
        ])))
    }

    @Test func aRunMovesBetweenTheModelAndATool() {
        let store = HomeStore(source: MockHomeSource(options: .immediate))
        store.handle(.connection(.online))
        activity(store, "Thinking")
        #expect(!store.toolRuns.contains(conv), "the model works: thinking")
        activity(store, "Running swift test")
        #expect(store.toolRuns.contains(conv), "a tool call's line: the tool look")
        activity(store, "Writing the reply")
        #expect(!store.toolRuns.contains(conv))
        activity(store, "Editing src/app.ts")
        store.handle(.live(.snapshot(conversation: conv, runs: [])))
        #expect(!store.toolRuns.contains(conv), "the run ended: no tool")
    }

    @Test func aSilentRunClearsItsActivityWithoutWaitingForAnotherMessage() {
        let store = HomeStore(source: MockHomeSource(options: .immediate))
        store.handle(.connection(.online))
        activity(store, "Writing the reply")
        func send(_ text: String, seq: UInt64, final: Bool) {
            let delta = HomeLiveDelta(conversation: conv, author: chief, run: "run_1", step: "answer",
                                      isTalk: true, seq: seq, text: text, isFinal: final)
            store.handle(.live(.delta(delta)))
        }
        send(" NO_", seq: 0, final: false)
        send("REPLY ", seq: 1, final: true)
        #expect(store.liveRun(in: conv)?.activity?.line == "Writing the reply")
        let done = HomeLiveRunChange(conversation: conv, author: chief, run: "run_1", turn: nil, status: "done")
        store.handle(.live(.run(done)))
        #expect(store.liveRun(in: conv) == nil)
        #expect(store.timeline(for: conv).streams.isEmpty)
        activity(store, "Writing the reply")
        send("late", seq: 0, final: true)
        #expect(store.liveRun(in: conv) == nil)
    }

    @Test func aLiteralMentionOfTheSilenceMarkerKeepsItsReplyUntilPosted() {
        let store = HomeStore(source: MockHomeSource(options: .immediate))
        store.handle(.connection(.online))
        activity(store, "Writing the reply")
        let text = "NO_REPLY is the value you asked about."
        let delta = HomeLiveDelta(conversation: conv, author: chief, run: "run_1", step: "answer",
                                  isTalk: true, seq: 0, text: text, isFinal: true)
        store.handle(.live(.delta(delta)))
        let done = HomeLiveRunChange(conversation: conv, author: chief, run: "run_1", turn: nil, status: "done")
        store.handle(.live(.run(done)))
        #expect(store.liveRun(in: conv)?.text == text)
    }

    @Test func aRowOnlyFinalAnswerControlsWhetherAPostIsExpected() {
        for ordinary in [false, true] {
            let store = HomeStore(source: MockHomeSource(options: .immediate))
            store.handle(.connection(.online))
            activity(store, "Writing the reply")
            let delta = HomeLiveDelta(conversation: conv, author: chief, run: "run_1", step: "progress",
                                      isTalk: true, seq: 0, text: "Checking the result.", isFinal: true)
            store.handle(.live(.delta(delta)))
            var update = HomeLiveRunChange(conversation: conv, author: chief, run: "run_1", turn: nil, status: "running")
            update.talkRows = [.init(id: "final", place: 4, revision: 7, text: "NO_REPLY")]
            store.handle(.live(.run(update)))
            if ordinary {
                update.talkRows = [.init(id: "final", place: 4, revision: 8, text: "NO_REPLY is the token.")]
                store.handle(.live(.run(update)))
                update.talkRows = [.init(id: "final", place: 4, revision: 7, text: "NO_REPLY")]
                store.handle(.live(.run(update)))
            }
            update.talkRows = [.init(id: "progress", place: 1, revision: 1, text: "Checking the result.")]
            store.handle(.live(.run(update)))
            #expect(store.liveRun(in: conv)?.text == "Checking the result.")
            update.talkRows = []
            update.status = "done"
            store.handle(.live(.run(update)))
            #expect((store.liveRun(in: conv) != nil) == ordinary)
        }
    }

    @Test func aLaterStreamCanReplaceASavedTalkInEitherDirection() {
        for silent in [false, true] {
            let store = HomeStore(source: MockHomeSource(options: .immediate))
            store.handle(.connection(.online))
            activity(store, "Writing the reply")
            var update = HomeLiveRunChange(conversation: conv, author: chief, run: "run_1", turn: nil, status: "running")
            update.talkRows = [.init(id: "old", place: 1, revision: 1, text: silent ? "Progress" : "NO_REPLY")]
            store.handle(.live(.run(update)))
            let delta = HomeLiveDelta(conversation: conv, author: chief, run: "run_1", step: "answer",
                                      isTalk: true, seq: 0, text: silent ? "NO_REPLY" : "The result.", isFinal: true)
            store.handle(.live(.delta(delta)))
            update.status = "done"
            update.talkRows = []
            store.handle(.live(.run(update)))
            #expect((store.liveRun(in: conv) == nil) == silent)
        }
    }

    @Test func reconnectRecoversTheLastRowWithoutOverridingNewerFrames() {
        for stream in [false, true] {
            let store = HomeStore(source: MockHomeSource(options: .immediate))
            store.handle(.connection(.online))
            activity(store, "Writing the reply")
            var update = HomeLiveRunChange(conversation: conv, author: chief, run: "run_1", turn: nil, status: "running")
            update.talkRows = [.init(id: "old", place: 1, revision: 1, text: "Progress")]
            store.handle(.live(.run(update)))
            activity(store, "Writing the reply")
            if stream {
                let delta = HomeLiveDelta(conversation: conv, author: chief, run: "run_1", step: "new",
                                          isTalk: true, seq: 0, text: "Full reply", isFinal: true)
                store.handle(.live(.delta(delta)))
            }
            let row = HomeLiveRunSnapshot.Step(step: "quiet", isTalk: true, seq: 0, text: "NO_REPLY",
                                               place: 4, rowRevision: 6)
            store.handle(.live(.rows(conversation: conv, author: chief, run: "run_1", steps: [row])))
            update.talkRows = []
            update.status = "done"
            store.handle(.live(.run(update)))
            #expect((store.liveRun(in: conv) != nil) == stream)
        }
    }

    @Test func anEarlierReadCannotSupersedeTheFirstTalkFrame() {
        for silent in [true, false] {
            let store = HomeStore(source: MockHomeSource(options: .immediate))
            store.handle(.connection(.online))
            activity(store, "Writing the reply")
            let delta = HomeLiveDelta(conversation: conv, author: chief, run: "run_1", step: "now",
                                      isTalk: true, seq: 0, text: silent ? "NO_REPLY" : "Full answer", isFinal: true)
            store.handle(.live(.delta(delta)))
            let row = HomeLiveRunSnapshot.Step(step: "earlier", isTalk: true, seq: 0, text: silent ? "Progress" : "NO_REPLY",
                                               place: 4, rowRevision: 6)
            store.handle(.live(.rows(conversation: conv, author: chief, run: "run_1", steps: [row])))
            store.handle(.live(.run(HomeLiveRunChange(conversation: conv, author: chief, run: "run_1", turn: nil, status: "done"))))
            #expect((store.liveRun(in: conv) == nil) == silent)
        }
    }

    @Test func aDoneRunCanStillSettleAfterItsRowFetchOrAnotherTerminalUpdate() {
        for terminal in ["failed", "cancelled", "rows"] {
            let store = HomeStore(source: MockHomeSource(options: .immediate))
            store.handle(.connection(.online))
            activity(store, "Writing the reply")
            let delta = HomeLiveDelta(conversation: conv, author: chief, run: "run_1", step: "first",
                                      isTalk: true, seq: 0, text: "Checking.", isFinal: true)
            store.handle(.live(.delta(delta)))
            var update = HomeLiveRunChange(conversation: conv, author: chief, run: "run_1", turn: nil, status: "running")
            update.talkRows = [.init(id: "first", place: 1, revision: 1, text: "Checking.")]
            store.handle(.live(.run(update)))
            activity(store, "Writing the reply")
            update.talkRows = []
            update.status = "done"
            store.handle(.live(.run(update)))
            #expect(store.liveRun(in: conv)?.text == "Checking.")
            if terminal == "rows" {
                let row = HomeLiveRunSnapshot.Step(step: "last", isTalk: true, seq: 0, text: "NO_REPLY", place: 4)
                store.handle(.live(.rows(conversation: conv, author: chief, run: "run_1", steps: [row])))
            } else {
                update.status = terminal
                store.handle(.live(.run(update)))
            }
            #expect(store.liveRun(in: conv) == nil)
        }
    }

    // A tool can commit the reply first, followed by the identical last
    // talk and an empty done record. There is no second post to wait for.
    @Test func aCommittedToolReplyClosesOnlyTheMatchingCompletedRun() {
        for ordering in ["before", "between", "after", "snapshot", "lateRows", "caption"] {
            let store = HomeStore(source: MockHomeSource(options: .immediate))
            store.handle(.connection(.online))
            activity(store, "Writing the reply")
            var sent = directReply()
            if ordering == "caption" {
                sent.parts.append(.attachment(.init(hash: "a", name: "report.pdf", mimeType: "application/pdf", byteCount: 1)))
            }
            let delta = HomeLiveDelta(conversation: conv, author: chief, run: "run_1", step: "answer",
                                      isTalk: true, seq: 0, text: ordering == "lateRows" ? "Working" : "Workspace closed.", isFinal: true)
            if ordering == "before" { store.handle(.message(sent, rev: 1)) }
            store.handle(.live(.delta(delta)))
            if ordering != "after" && ordering != "before" { store.handle(.message(sent, rev: 1)) }
            if ordering == "snapshot" { activity(store, "Writing the reply") }
            #expect(store.liveRun(in: conv) != nil, "The run is still active \(ordering)")
            let done = HomeLiveRunChange(conversation: conv, author: chief, run: "run_1", turn: nil, status: "done")
            store.handle(.live(.run(done)))
            if ordering == "after" { store.handle(.message(sent, rev: 1)) }
            if ordering == "lateRows" {
                #expect(store.liveRun(in: conv) != nil)
                let row = HomeLiveRunSnapshot.Step(step: "answer", isTalk: true, seq: 0, text: "Workspace closed.", place: 8)
                store.handle(.live(.rows(conversation: conv, author: chief, run: "run_1", steps: [row])))
            }
            #expect(store.liveRun(in: conv) == nil, "Already posted \(ordering)")
            #expect(store.timeline(for: conv).streams.isEmpty)
        }
    }

    @Test func unrelatedOrIntermediatePostsCannotReplaceTheFinalAnswer() {
        var file = directReply()
        file.parts = [.attachment(.init(hash: "a", name: "Workspace closed.", mimeType: "application/pdf", byteCount: 1))]
        for message in [file, directReply(text: "Started."), directReply(turn: "run_10"), directReply(turn: "other"),
                        directReply(fingerprint: "no"), directReply(author: me), directReply(conversation: "conv_b")] {
            let store = HomeStore(source: MockHomeSource(options: .immediate))
            store.handle(.connection(.online))
            activity(store, "Writing the reply")
            let delta = HomeLiveDelta(conversation: conv, author: chief, run: "run_1", step: "answer",
                                      isTalk: true, seq: 0, text: "Workspace closed.", isFinal: true)
            store.handle(.live(.delta(delta)))
            store.handle(.message(message, rev: 1))
            store.handle(.live(.run(HomeLiveRunChange(conversation: conv, author: chief, run: "run_1", turn: nil, status: "done"))))
            #expect(store.liveRun(in: conv)?.text == "Workspace closed.")
            let retry = directReply(turn: "run_10", seq: 2, wrapper: "delivery-2-")
            store.handle(.message(retry, rev: 2))
            #expect(store.liveRun(in: conv)?.text == "Workspace closed.")
        }
    }

    @Test func aToolReplyInTheTranscriptSettlesOnlyAfterTheRunEnds() {
        for pageFirst in [true, false] {
            let store = HomeStore(source: MockHomeSource(options: .immediate))
            store.handle(.connection(.online))
            store.mirror.beginLoading(conv)
            activity(store, "Writing the reply")
            store.handle(.message(directReply(text: "Started.", fingerprint: "0000000000000001"), rev: 1))
            var summary = ConversationSummary(id: conv, participants: [], createdAt: .distantPast, updatedAt: .distantPast)
            summary.lastSeq = 2
            summary.rev = 2
            let page = ConversationPage(conversation: summary, messages: [directReply(text: "Started.", fingerprint: "0000000000000001"), directReply(seq: 2)])
            if pageFirst { store.handle(.conversationPage(page)) }
            let delta = HomeLiveDelta(conversation: conv, author: chief, run: "run_1", step: "answer",
                                      isTalk: true, seq: 0, text: "Workspace closed.", isFinal: true)
            store.handle(.live(.delta(delta)))
            #expect(store.liveRun(in: conv) != nil)
            store.handle(.live(.run(HomeLiveRunChange(conversation: conv, author: chief, run: "run_1", turn: nil, status: "done"))))
            if !pageFirst { store.handle(.conversationPage(page)) }
            #expect(store.liveRun(in: conv) == nil)
        }
    }

    @Test func anOpenReadThatFinishesAfterDoneFindsTheDeliveredAnswer() async {
        let id = ConversationID("conv_chief")
        let mock = MockHomeSource(options: .immediate)
        let source = GatedHomeSource(mock)
        let store = HomeStore(source: source)
        store.handle(.connection(.online))
        let key = IdempotencyKey("send-conv_chief-run_1-1234567890abcdee")
        let seq = await mock.post("Workspace closed.", from: chief, in: id, key: key)
        #expect(seq != nil)
        source.hold()
        let loading = store.beginOpen(id)
        defer { store.close(id) }
        let delta = HomeLiveDelta(conversation: id, author: chief, run: "run_1", step: "answer",
                                  isTalk: true, seq: 0, text: "Workspace closed.", isFinal: true)
        store.handle(.live(.delta(delta)))
        store.handle(.live(.run(HomeLiveRunChange(conversation: id, author: chief, run: "run_1", turn: nil, status: "done"))))
        #expect(store.liveRun(in: id) != nil)
        source.release()
        await loading.value
        #expect(store.liveRun(in: id) == nil)
    }

    @Test func aReconnectCanCompleteTheSamePartialStep() {
        for final in ["NO_REPLY", "Workspace closed."] {
            let store = HomeStore(source: MockHomeSource(options: .immediate))
            store.handle(.connection(.online))
            let partial = HomeLiveRunSnapshot.Step(step: "answer", isTalk: true, seq: 1, text: String(final.dropLast(2)))
            let activity = HomeLiveActivity(line: "Writing the reply", since: .distantPast)
            let snapshot = HomeLiveRunSnapshot(author: chief, run: "run_1", steps: [partial], activity: activity)
            store.handle(.live(.snapshot(conversation: conv, runs: [snapshot])))
            if final != "NO_REPLY" { store.handle(.message(directReply(), rev: 1)) }
            let row = HomeLiveRunSnapshot.Step(step: "answer", isTalk: true, seq: 0, text: final, place: 8, rowRevision: 4)
            let progress = HomeLiveRunSnapshot.Step(step: "progress", isTalk: true, seq: 0, text: "Checking.", place: 1, rowRevision: 1)
            store.handle(.live(.rows(conversation: conv, author: chief, run: "run_1", steps: [progress, row])))
            store.handle(.live(.run(HomeLiveRunChange(conversation: conv, author: chief, run: "run_1", turn: nil, status: "done"))))
            #expect(store.liveRun(in: conv) == nil)
        }
    }

    @Test func aSecondReconnectCanFreeAPartialBeforeTheFinalRead() {
        for final in ["NO_REPLY", "Workspace closed."] {
            let store = HomeStore(source: MockHomeSource(options: .immediate))
            store.handle(.connection(.online))
            let partial = HomeLiveRunSnapshot.Step(step: "answer", isTalk: true, seq: 1, text: String(final.dropLast(2)))
            let snapshot = HomeLiveRunSnapshot(author: chief, run: "run_1", steps: [partial], activity: nil)
            store.handle(.live(.snapshot(conversation: conv, runs: [snapshot])))
            if final != "NO_REPLY" { store.handle(.message(directReply(), rev: 1)) }
            let progress = HomeLiveRunSnapshot.Step(step: "progress", isTalk: true, seq: 0, text: "Checking.", place: 1, rowRevision: 1)
            store.handle(.live(.rows(conversation: conv, author: chief, run: "run_1", steps: [progress])))
            activity(store, "Writing the reply")
            store.handle(.live(.run(HomeLiveRunChange(conversation: conv, author: chief, run: "run_1", turn: nil, status: "done"))))
            #expect(store.liveRun(in: conv) != nil)
            let row = HomeLiveRunSnapshot.Step(step: "answer", isTalk: true, seq: 0, text: final, place: 8, rowRevision: 4)
            store.handle(.live(.rows(conversation: conv, author: chief, run: "run_1", steps: [progress, row])))
            #expect(store.liveRun(in: conv) == nil)
        }
    }

    @Test func aConfirmedProgressFrameDoesNotHideALaterSilentOrDeliveredRow() {
        for final in ["NO_REPLY", "Workspace closed."] {
            for order in ["early", "late", "freed", "reversed", "stale", "longer", "staleEarly", "longerEarly"] {
                let store = HomeStore(source: MockHomeSource(options: .immediate))
                store.handle(.connection(.online))
                activity(store, "Writing the reply")
                let progress = HomeLiveDelta(conversation: conv, author: chief, run: "run_1", step: "p",
                                             isTalk: true, seq: 0, text: "Checking.", isFinal: true)
                store.handle(.live(.delta(progress)))
                if order == "freed" || order.hasPrefix("stale") || order.hasPrefix("longer") {
                    var update = HomeLiveRunChange(conversation: conv, author: chief, run: "run_1", turn: nil, status: "running")
                    update.talkRows = [.init(id: "p", place: 1, revision: 1, text: "Checking.")]
                    store.handle(.live(.run(update)))
                    let text = order.hasPrefix("stale") ? final + " More" : (order.hasPrefix("longer") ? final : String(final.dropLast(2)))
                    let partial = HomeLiveRunSnapshot.Step(step: "answer", isTalk: true, seq: 1, text: text)
                    let snap = HomeLiveRunSnapshot(author: chief, run: "run_1", steps: [partial], activity: nil)
                    store.handle(.live(.snapshot(conversation: conv, runs: [snap])))
                }
                activity(store, "Writing the reply")
                if final != "NO_REPLY" { store.handle(.message(directReply(), rev: 1)) }
                let earlier = HomeLiveRunSnapshot.Step(step: "p", isTalk: true, seq: 0, text: "Checking.", place: 1, rowRevision: 1)
                let answer = order.hasPrefix("longer") ? final + " More details." : final
                let later = HomeLiveRunSnapshot.Step(step: "answer", isTalk: true, seq: 0, text: answer, place: 8, rowRevision: 4)
                let rows = order == "reversed" ? [later, earlier] : [earlier, later]
                let beforeDone = order == "early" || order.hasSuffix("Early")
                if beforeDone { store.handle(.live(.rows(conversation: conv, author: chief, run: "run_1", steps: rows))) }
                store.handle(.live(.run(HomeLiveRunChange(conversation: conv, author: chief, run: "run_1", turn: nil, status: "done"))))
                if !beforeDone { store.handle(.live(.rows(conversation: conv, author: chief, run: "run_1", steps: rows))) }
                #expect((store.liveRun(in: conv) == nil) == !(order.hasPrefix("stale") || order.hasPrefix("longer")))
            }
        }
    }

    @Test func anEarlierStepEndingLateCannotReplaceTheLastUnplacedAnswer() {
        for placement: UInt64? in [nil, 1] {
            let store = HomeStore(source: MockHomeSource(options: .immediate))
            store.handle(.connection(.online))
            let progress = HomeLiveRunSnapshot.Step(step: "p", isTalk: true, seq: 0, text: "Checking", place: placement)
            let final = HomeLiveRunSnapshot.Step(step: "answer", isTalk: true, seq: 0, text: "NO_REPLY")
            let snapshot = HomeLiveRunSnapshot(author: chief, run: "run_1", steps: [progress, final], activity: nil)
            store.handle(.live(.snapshot(conversation: conv, runs: [snapshot])))
            let tail = HomeLiveDelta(conversation: conv, author: chief, run: "run_1", step: "p",
                                     isTalk: true, seq: 1, text: ".", isFinal: true)
            store.handle(.live(.delta(tail)))
            store.handle(.live(.run(HomeLiveRunChange(conversation: conv, author: chief, run: "run_1", turn: nil, status: "done"))))
            #expect(store.liveRun(in: conv) == nil)
        }
    }

    @Test func aLateProgressDeltaCannotClaimTheFreedUnplacedAnswer() {
        let store = HomeStore(source: MockHomeSource(options: .immediate))
        store.handle(.connection(.online))
        let progress = HomeLiveRunSnapshot.Step(step: "p", isTalk: true, seq: 0, text: "Workspace closed")
        let answer = HomeLiveRunSnapshot.Step(step: "answer", isTalk: true, seq: 0, text: "The actual answer")
        for steps in [[progress, answer], [progress]] {
            let snapshot = HomeLiveRunSnapshot(author: chief, run: "run_1", steps: steps, activity: nil)
            store.handle(.live(.snapshot(conversation: conv, runs: [snapshot])))
        }
        let older = HomeLiveRunSnapshot.Step(step: "answer", isTalk: true, seq: 0, text: "The actual", place: 8, rowRevision: 2)
        store.handle(.live(.rows(conversation: conv, author: chief, run: "run_1", steps: [older])))
        store.handle(.message(directReply(), rev: 1))
        let tail = HomeLiveDelta(conversation: conv, author: chief, run: "run_1", step: "p",
                                 isTalk: true, seq: 1, text: ".", isFinal: true)
        store.handle(.live(.delta(tail)))
        store.handle(.live(.run(HomeLiveRunChange(conversation: conv, author: chief, run: "run_1", turn: nil, status: "done"))))
        #expect(store.liveRun(in: conv) != nil)
    }

    @Test func snapshotProgressCannotOvertakeAnUnchangedAnswer() {
        for silent in [true, false] {
            let store = HomeStore(source: MockHomeSource(options: .immediate))
            store.handle(.connection(.online))
            let answer = HomeLiveRunSnapshot.Step(step: "answer", isTalk: true, seq: 0, text: silent ? "NO_REPLY" : "A different answer")
            for seq: UInt64 in [0, 1] {
                let p = HomeLiveRunSnapshot.Step(step: "p", isTalk: true, seq: seq, text: seq == 0 ? "Workspace closed" : "Workspace closed.")
                let snapshot = HomeLiveRunSnapshot(author: chief, run: "run_1", steps: [p, answer], activity: nil)
                store.handle(.live(.snapshot(conversation: conv, runs: [snapshot])))
            }
            store.handle(.message(directReply(), rev: 1))
            store.handle(.live(.run(HomeLiveRunChange(conversation: conv, author: chief, run: "run_1", turn: nil, status: "done"))))
            #expect((store.liveRun(in: conv) == nil) == silent)
        }
    }

    @Test func aReleasedRestartSettlesForAnyOrderOfReadSendAndDone() {
        for order in ["rsd", "rds", "dsr", "drs", "srd", "sdr"] {
            let store = HomeStore(source: MockHomeSource(options: .immediate))
            store.handle(.connection(.online))
            let progress = HomeLiveRunSnapshot.Step(step: "p", isTalk: true, seq: 0, text: "Checking.", place: 1)
            let partial = HomeLiveRunSnapshot.Step(step: "answer", isTalk: true, seq: 0, text: "Working")
            for steps in [[progress, partial], [progress]] {
                let snapshot = HomeLiveRunSnapshot(author: chief, run: "run_1", steps: steps, activity: nil)
                store.handle(.live(.snapshot(conversation: conv, runs: [snapshot])))
            }
            let row = HomeLiveRunSnapshot.Step(step: "answer", isTalk: true, seq: 0, text: "Workspace closed.", place: 8, rowRevision: 3)
            for event in order {
                switch event {
                case "r": store.handle(.live(.rows(conversation: conv, author: chief, run: "run_1", steps: [row])))
                case "s": store.handle(.message(directReply(), rev: 1))
                default: store.handle(.live(.run(HomeLiveRunChange(conversation: conv, author: chief, run: "run_1", turn: nil, status: "done"))))
                }
            }
            #expect(store.liveRun(in: conv) == nil, "Order \(order)")
        }
    }

    @Test func aReplacementReadCannotRegressAConfirmedRevisionOfTheSameStep() {
        for revision: UInt64? in [1, 2, nil, 4] {
            let store = HomeStore(source: MockHomeSource(options: .immediate))
            store.handle(.connection(.online))
            activity(store, "Writing the reply")
            var update = HomeLiveRunChange(conversation: conv, author: chief, run: "run_1", turn: nil, status: "running")
            update.talkRows = [.init(id: "answer", place: 8, revision: 3, text: "The actual answer")]
            store.handle(.live(.run(update)))
            let live = HomeLiveDelta(conversation: conv, author: chief, run: "run_1", step: "answer", isTalk: true,
                                     seq: 0, text: "The actual answer", isFinal: true)
            store.handle(.live(.delta(live)))
            let row = HomeLiveRunSnapshot.Step(step: "answer", isTalk: true, seq: 0, text: "Workspace closed.", place: 8, rowRevision: revision)
            store.handle(.live(.rows(conversation: conv, author: chief, run: "run_1", steps: [row])))
            store.handle(.message(directReply(), rev: 1))
            update.status = "done"
            update.talkRows = []
            store.handle(.live(.run(update)))
            #expect((store.liveRun(in: conv) == nil) == (revision == 4))
        }
    }

    @Test func anOldSendThatIsAPrefixCannotDismissTheFullReply() {
        let store = HomeStore(source: MockHomeSource(options: .immediate))
        store.handle(.connection(.online))
        let partial = HomeLiveRunSnapshot.Step(step: "answer", isTalk: true, seq: 0, text: "Workspace closed")
        let snapshot = HomeLiveRunSnapshot(author: chief, run: "run_1", steps: [partial], activity: nil)
        store.handle(.live(.snapshot(conversation: conv, runs: [snapshot])))
        store.handle(.message(directReply(), rev: 1))
        let tail = HomeLiveDelta(conversation: conv, author: chief, run: "run_1", step: "answer",
                                 isTalk: true, seq: 1, text: ". More details.", isFinal: true)
        store.handle(.live(.delta(tail)))
        store.handle(.live(.run(HomeLiveRunChange(conversation: conv, author: chief, run: "run_1", turn: nil, status: "done"))))
        let stale = HomeLiveRunSnapshot.Step(step: "answer", isTalk: true, seq: 0, text: "Workspace closed.", place: 1, rowRevision: 2)
        store.handle(.live(.rows(conversation: conv, author: chief, run: "run_1", steps: [stale])))
        #expect(store.liveRun(in: conv)?.text == "Workspace closed. More details.")
    }

    @Test func aPreviewOrJoinedSendChecksTheWholeFinalText() {
        for (answer, expected) in [("Report\nhttps://example.com\nReady.", true),
                                   ("Report\n\nhttps://example.com\n\nReady.", true),
                                   ("Report\n\nhttps://example.com\n\nDifferent.", false),
                                   ("Report", false), ("https://example.com", false), ("Ready.", false), ("Workspace closed.", true)] {
            let store = HomeStore(source: MockHomeSource(options: .immediate))
            store.handle(.connection(.online))
            activity(store, "Writing the reply")
            var sent = directReply(text: "Started.\n\nWorkspace closed.")
            if answer == "Ready." {
                sent.parts = [.linkPreview(LinkPreview(url: "https://example.com", title: "Example")), .text("Checking.\n\nReady.")]
            } else if answer.hasPrefix("Report") || answer.hasPrefix("https") {
                sent.parts = [.text("Report"), .linkPreview(LinkPreview(url: "https://example.com", title: "Example")), .text("Ready.")]
            }
            store.handle(.message(sent, rev: 1))
            let delta = HomeLiveDelta(conversation: conv, author: chief, run: "run_1", step: "answer",
                                      isTalk: true, seq: 0, text: answer, isFinal: true)
            store.handle(.live(.delta(delta)))
            store.handle(.live(.run(HomeLiveRunChange(conversation: conv, author: chief, run: "run_1", turn: nil, status: "done"))))
            #expect((store.liveRun(in: conv) == nil) == expected)
        }
    }

    private func directReply(text: String = "Workspace closed.", turn: String = "run_1", fingerprint: String = "3b199e2fd9312f9a",
                             author: ParticipantID? = nil, conversation: String = "conv_a", seq: Seq = 1, wrapper: String = "") -> Message {
        Message(id: MessageID("msg_\(seq)"), conversation: ConversationID(conversation), seq: seq,
                clientMessageID: IdempotencyKey("\(wrapper)send-\(conversation)-\(turn)-\(fingerprint)"),
                author: author ?? chief, parts: [.text(text)], createdAt: .distantPast)
    }

    @Test func modelLinesAreNotTools() {
        for line in HomeLiveActivity.modelLines {
            #expect(!HomeLiveActivity(line: line, since: .distantPast).isTool)
        }
        #expect(HomeLiveActivity(line: "Reading README.md", since: .distantPast).isTool)
    }

    private func row(_ parts: [MessagePart], author: ParticipantID) -> InboxRow {
        var summary = ConversationSummary(id: conv, participants: [], createdAt: .distantPast, updatedAt: .distantPast)
        summary.lastMessage = Message(id: MessageID("msg_1"), conversation: conv, seq: 1, clientMessageID: IdempotencyKey("k1"),
                                      author: author, parts: parts, createdAt: .distantPast)
        return InboxRow(summary: summary, kind: .chief, title: "Chief", preview: "", previewAuthor: nil,
                        timestamp: .distantPast, unread: 1, isPinned: false, isSending: false, hasFailedSend: false, isTyping: false)
    }

    @Test func anOpenQuestionOrApprovalWaitsOnThePerson() {
        let pending = AgentQuestion(id: "q1", source: .init(harness: .claude, session: "s1"),
                                    items: [.init(id: "i1", prompt: "Which branch?", options: [])])
        #expect(row([.question(pending)], author: chief).waitsOnPerson(me: me))
        var answered = pending
        answered.state = .answered(AgentQuestionAnswer(selections: [:], respondent: nil, answeredAtMs: nil))
        #expect(!row([.question(answered)], author: chief).waitsOnPerson(me: me), "answered: nothing waits")

        let approval = ApprovalRef(request: "r1", prompt: "Run the migration?", options: ["Yes", "No"])
        #expect(row([.approval(approval)], author: chief).waitsOnPerson(me: me))
        #expect(!row([.approval(ApprovalRef(request: "r1", prompt: "Run?", options: ["Yes"], decided: "Yes"))], author: chief)
            .waitsOnPerson(me: me), "decided: nothing waits")

        #expect(!row([.text("All done.")], author: chief).waitsOnPerson(me: me), "a plain reply is done, not waiting")
        #expect(!row([.approval(approval)], author: me).waitsOnPerson(me: me), "my own message never waits on me")
    }
}
