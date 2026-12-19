#if os(iOS)
import Foundation
import Testing
@testable import CmuxMobileAgentChat

/// The Mac's chat rows the phone now runs (cmux#25834 slice C): cmux slash commands, Edit and
/// Resend of an earlier prompt (the turn its fork goes through), Resume of a paused queue,
/// and the frames a video goes with.
@MainActor
@Suite struct ChatRowsParityTests {
    final class Recorder: AgentSessionSource {
        let summary: AgentSessionSummary
        var sent: [AgentClientIntent] = []
        init(harness: String = "claude") {
            summary = AgentSessionSummary(id: "s", name: "S", harness: harness, agentName: "Claude", cwd: "~", workspaceTitle: "w", macName: "m")
        }
        func events() -> AsyncStream<AgentSessionEvent> { AsyncStream { _ in } }
        func send(_ intent: AgentClientIntent) { sent.append(intent) }
    }

    private func turn(_ store: AgentChatStore, _ id: String, _ prompt: String, _ status: AgentTurn.Status = .completed, seq: Int?) {
        store.apply(.userMessage(text: prompt, promptId: "p-\(id)", turnId: id, attachments: [], at: Date()))
        store.apply(.turnStarted(turnId: id, at: Date()))
        store.apply(.turnResult(turnId: id, status: status, errorText: status == .failed ? "boom" : nil, at: Date()))
        if let seq { store.apply(.turnSeq(turnId: id, seq: seq)) }
    }

    @Test func choosingACommandPreservesDraftTextUnlessCompletingASlashQuery() {
        let draft = "Review the changes\n  keep indentation."
        #expect(ChatComposer.insertingCommand("review", into: draft, completing: false) == "/review " + draft)
        #expect(ChatComposer.insertingCommand("review", into: "/rev", completing: true) == "/review ")
        #expect(ChatComposer.insertingCommand("review", into: "/tmp/test", completing: false) == "/review /tmp/test")
        #expect(ChatComposer.insertingCommand("review", into: "/review text", completing: false) == "/review text")
        #expect(ChatComposer.insertingCommand("review", into: "/review\nfile", completing: false) == "/review\nfile")
        #expect(ChatComposer.insertingCommand("review", into: "/REVIEW text", completing: false) == "/REVIEW text")
        #expect(ChatComposer.insertingCommand("review", into: "", completing: false) == "/review ")
    }

    @Test func slashCommandsParseOnlyAloneAtTheStart() {
        #expect(CmuxSlashCommand.parse("/status")?.command == .status)
        #expect(CmuxSlashCommand.parse("  /Fork ")?.command == .fork)
        let continued = CmuxSlashCommand.parse("/continue Codex")
        #expect(continued?.command == .continue && continued?.args == "Codex")
        #expect(CmuxSlashCommand.parse("please /fork") == nil)
        #expect(CmuxSlashCommand.parse("/btw why?") == nil, "a side chat is the Mac app's only (btw.remote)")
        #expect(CmuxSlashCommand.parse("/compact") == nil, "the agent's own commands go to it as typed")
    }

    @Test func slashCommandRefusalsUseTheMacWording() {
        #expect(CmuxSlashCommand.fork.refusal(args: "x", canFork: true, isRunning: false, targets: nil) == "/fork does not take arguments")
        #expect(CmuxSlashCommand.fork.refusal(args: "", canFork: false, isRunning: false, targets: nil) == "Fork is unavailable for this chat right now")
        #expect(CmuxSlashCommand.fork.refusal(args: "", canFork: true, isRunning: true, targets: nil) != nil)
        #expect(CmuxSlashCommand.fork.refusal(args: "", canFork: true, isRunning: false, targets: nil) == nil)
        let targets = [AgentHandoffTarget(id: "codex", name: "Codex")]
        #expect(CmuxSlashCommand.continue.refusal(args: "gemini", canFork: true, isRunning: false, targets: targets) == "No matching harness for /continue")
        #expect(CmuxSlashCommand.target("codex", in: targets)?.id == "codex")
        #expect(CmuxSlashCommand.target("CODEX", in: targets)?.name == "Codex")
        #expect(CmuxSlashCommand.status.refusal(args: "", canFork: false, isRunning: true, targets: nil) == nil)
    }

    @Test func slashRunsStatusAndFallsBackToHandoffList() async {
        let store = AgentChatStore(source: Recorder())
        let surface = AgentChatSurface()
        // A refusal leaves the draft intact. Status must never consume the user's text.
        #expect(await surface.run(.status, args: "keep this", store: store) != nil)
        #expect(!surface.showStatus)
        #expect(await surface.run(.status, args: "", store: store) == nil)
        #expect(surface.showStatus)
        #expect(await surface.run(.continue, args: "", store: store) == nil)
        #expect(surface.parityRoute == .handoff)
        // No workspace tab: /fork is refused, never sent to the agent.
        #expect(await surface.run(.fork, args: "", store: store) == "Fork is unavailable for this chat right now")
    }

    @Test func slashForkRunsTheTabFork() async {
        let store = AgentChatStore(source: Recorder())
        let surface = AgentChatSurface()
        final class Count { var forks = 0 }
        let count = Count()
        surface.tabActions = AgentChatTabActions(fork: { count.forks += 1 }, editAndResend: { _, _ in false })
        #expect(await surface.run(.fork, args: "", store: store) == nil)
        #expect(count.forks == 1)
    }

    @Test func earlierPromptForksThroughTheCompletedTurnBeforeIt() {
        let store = AgentChatStore(source: Recorder())
        turn(store, "t1", "first", seq: 12)
        turn(store, "t2", "second", seq: 30)
        turn(store, "t3", "third", seq: 44)
        let turns = store.turns
        #expect(store.editForkSeq(for: turns[0]) == nil, "a chat's first prompt has no turn before it")
        #expect(store.editForkSeq(for: turns[1]) == 12)
        #expect(store.editForkSeq(for: turns[2]) == 30)
    }

    @Test func earlierPromptNeedsAnAnsweredTurnAndAForkingAgent() {
        let store = AgentChatStore(source: Recorder())
        turn(store, "t1", "first", .failed, seq: 5)
        turn(store, "t2", "second", seq: 9)
        #expect(store.editForkSeq(for: store.turns[1]) == nil, "the turn before it failed")
        let other = AgentChatStore(source: Recorder(harness: "opencode"))
        turn(other, "t1", "first", seq: 5)
        turn(other, "t2", "second", seq: 9)
        #expect(other.editForkSeq(for: other.turns[1]) == nil, "only Claude and Codex fork through an earlier turn")
        let routed = AgentChatStore(source: Recorder(harness: "claude-sr"))
        turn(routed, "t1", "first", seq: 5)
        turn(routed, "t2", "second", seq: 9)
        #expect(routed.editForkSeq(for: routed.turns[1]) == 5)
    }

    @Test func pausedQueueResumes() {
        let source = Recorder()
        let store = AgentChatStore(source: source)
        store.resumeQueue()
        #expect(source.sent.isEmpty, "nothing is held")
        store.apply(.queued(text: "next", promptId: "q1", position: 0))
        store.apply(.queuePaused(true, reason: nil))
        #expect(store.queuePaused)
        store.resumeQueue()
        #expect(source.sent == [.resumeQueue])
        store.apply(.queuePaused(false, reason: nil))
        #expect(!store.queuePaused)
        store.apply(.queuePaused(true, reason: "stop"))
        #expect(store.queuePauseReason == "stop")
    }

    @Test func videoFrameTextMatchesTheMac() {
        #expect(AgentVideo.frameTime(0) == "0:00.0")
        #expect(AgentVideo.frameTime(65_430) == "1:05.4")
        #expect(AgentVideo.frameTime(3_723_000) == "1:02:03.0")
        let video = AgentVideo(durationMs: 16_000, width: 1920, height: 1080, frames: [
            .init(atMs: 2_000, jpeg: Data([1])), .init(atMs: 6_000, jpeg: Data([2])),
        ])
        #expect(video.framesNote(name: "clip.mov") == "Frames from the video clip.mov (0:16, 1920×1080), in order, at: 0:02.0, 0:06.0.")
        #expect(AgentVideo.frameName("clip.mov", atMs: 2_000) == "clip.mov frame at 0:02.0")
        #expect(AgentVideo.isFrameName("clip.mov frame at 0:02.0"))
        #expect(!AgentVideo.isFrameName("photo.png"))
        #expect(AgentVideo.isVideoName("IMG_0001.MOV") && !AgentVideo.isVideoName("a.pdf"))
    }

    /// The Mac's note read back (webviews sentVideos.ts): an hour-long video, a name with a
    /// parenthesis, the note twice (text and parts), and a note with no link (nothing to open).
    @Test func sentVideosReadTheirNotes() {
        let lines = [
            "Frames from the video take (2).mov (1:02:03, 1920×1080), in order, at: 0:00.0.",
            "Frames from the video take (2).mov (1:02:03, 1920×1080), in order, at: 0:00.0.",
            "Frames from the video gone.mov (0:05, 10×10), in order, at: 0:00.0.",
        ]
        let videos = AgentVideo.sentVideos(lines: lines, links: [.init(name: "take (2).mov", path: "/w/take (2).mov")],
                                           images: [.init(id: "a", name: "take (2).mov frame at 0:00.0")])
        #expect(videos.count == 1)
        #expect(videos.first?.video == AgentVideo(durationMs: 3_723_000, width: 1920, height: 1080, frames: []))
        #expect(videos.first?.posterID == "a")
        // This phone's own video (its frames in memory) draws its first frame as its poster.
        let own = AgentAttachment(id: "v", kind: .file, name: "clip.mov",
                                  video: AgentVideo(durationMs: 1_000, width: 2, height: 2, frames: [.init(atMs: 0, jpeg: Data([9]))]))
        #expect(own.picture?.data == Data([9]))
        #expect(AgentAttachment(kind: .file, name: "a.txt").picture == nil)
    }

    /// A note whose length would overflow (a person's own text that reads like one) never traps the
    /// record decoder: its video stays the link it was, a chip that opens the same file.
    @Test func sentVideoWithAnOverflowingLengthStaysItsChip() {
        let lines = [
            "Frames from the video clip.mov (9223372036854775807:00, 640×360), in order, at: 0:00.0.",
            "Frames from the video big.mov (99999999999999999999:00, 640×360), in order, at: 0:00.0.",
            "Frames from the video wide.mov (0:05, 99999999999999999999×360), in order, at: 0:00.0.",
        ]
        let links: [AgentVideo.SentLink] = [.init(name: "clip.mov", path: "/w/clip.mov"), .init(name: "big.mov", path: "/w/big.mov"),
                                            .init(name: "wide.mov", path: "/w/wide.mov")]
        let videos = AgentVideo.sentVideos(lines: lines, links: links, images: [])
        #expect(videos.map(\.name) == ["clip.mov", "big.mov", "wide.mov"])
        #expect(videos.allSatisfy { $0.video == nil && $0.macPath != nil })
        #expect(AgentVideo.lengthMs("9223372036854775807:00") == nil)
        #expect(AgentVideo.lengthMs("1:02:03") == 3_723_000)
    }

    @Test func sentBubbleLeavesTheFramesTextOut() {
        let names: [String?] = ["clip.mov frame at 0:02.0", "clip.mov frame at 0:06.0"]
        let text = "Look at this\nFrames from the video clip.mov (0:16, 1920×1080), in order, at: 0:02.0, 0:06.0.\nclip.mov frame at 0:02.0\nclip.mov frame at 0:06.0"
        #expect(AgentVideo.withoutFrameText(text, imageNames: names) == "Look at this")
        // Text that only looks like a note, with no frame images in the prompt, is the person's own.
        #expect(AgentVideo.withoutFrameText("clip.mov frame at 0:02.0", imageNames: []) == "clip.mov frame at 0:02.0")
    }

    @Test func newChatDraftGoesOnlyToItsWorkspaceOnce() {
        let directory = AgentSessionDirectory()
        let now = Date()
        directory.newChatDraft = .init(workspaceID: "pending-1", text: "fix the build", expiresAt: now + 60)
        let resolve: (String) -> String = { $0 == "pending-1" ? "w9" : $0 }
        #expect(directory.takeNewChatDraft(for: "w2", now: now, resolve: resolve) == nil, "another workspace's chat")
        #expect(directory.takeNewChatDraft(for: "w9", now: now, resolve: resolve) == "fix the build")
        #expect(directory.takeNewChatDraft(for: "w9", now: now, resolve: resolve) == nil, "once")
        directory.newChatDraft = .init(workspaceID: "w9", text: "late", expiresAt: now - 1)
        #expect(directory.takeNewChatDraft(for: "w9", now: now, resolve: resolve) == nil, "too old")
        #expect(directory.newChatDraft == nil)
    }

    @Test func pdfIsKnownByName() {
        #expect(AgentAttachment(kind: .file, name: "Brief.PDF").isPDF)
        #expect(!AgentAttachment(kind: .image, name: "x.pdf").isPDF)
        #expect(!AgentAttachment(kind: .file, name: "notes.txt").isPDF)
    }
}
#endif
