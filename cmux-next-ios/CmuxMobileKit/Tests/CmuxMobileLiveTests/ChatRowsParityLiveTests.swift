import CmuxMobileAgentChat
import Foundation
import Testing
@testable import CmuxMobileLive

/// The acpmux side of the phone's chat rows (cmux#25834 slice C): the records they read, the
/// prompt blocks a video or a PDF goes as, `/status`'s fields and Resume's call.
@Suite struct ChatRowsParityLiveTests {
    let records = AcpmuxRecords(sessionID: "s1")

    func json(_ string: String) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: Data(string.utf8)) }

    @Test func turnResultNamesItsSeq() throws {
        let result = try json(#"{"seq":41,"dir":"mux","kind":"turn_result","msg":{"status":"completed","turnId":"t7"}}"#)
        let events = records.map(result)
        guard case .turnResult("t7", .completed, nil, _, _, _)? = events.first else { Issue.record("no result"); return }
        #expect(events.last == .turnSeq(turnId: "t7", seq: 41))
    }

    /// A past turn read back without times (acpmux hub/load_history.rs) read "Worked for 0s".
    @Test func aPastTurnWithoutTimesSaysSo() throws {
        let past = try json(#"{"seq":42,"dir":"mux","kind":"turn_result","msg":{"status":"completed","turnId":"t8","untimed":true}}"#)
        guard case .turnResult("t8", .completed, nil, _, _, true)? = records.map(past).first else { Issue.record("not untimed"); return }
        let timed = try json(#"{"seq":43,"dir":"mux","kind":"turn_result","msg":{"status":"completed","turnId":"t9"}}"#)
        guard case .turnResult("t9", .completed, nil, _, _, false)? = records.map(timed).first else { Issue.record("not timed"); return }
    }

    @Test @MainActor func queuePausesAndResumes() throws {
        let paused = try json(#"{"seq":5,"dir":"mux","kind":"queue_paused","msg":{"turnId":"t","held":["p2"]}}"#)
        #expect(records.map(paused) == [.queuePaused(true, reason: nil)])
        let stop = try json(#"{"seq":6,"dir":"mux","kind":"queue_paused","msg":{"held":["p3"],"reason":"stop"}}"#)
        #expect(records.map(stop) == [.queuePaused(true, reason: "stop")])
        let resumed = try json(#"{"seq":7,"dir":"mux","kind":"queue_resumed","msg":{"queued":1}}"#)
        #expect(records.map(resumed) == [.queuePaused(false, reason: nil)])
        // A chat opened after the pause record still knows it from its state.
        let state = try json(#"{"queuePaused":true}"#)
        #expect(AcpmuxSessionSource.sessionState(state) == [.queuePaused(true, reason: nil)])
    }

    /// Leo, 2026-11-05, on an inbox notice under "Paused after an error": "Why is the thing still
    /// queued? ... don't show these kinds of things." A hold of only prompts that go in again by
    /// themselves pauses nothing, and acpmux's inbox notice is no queued prompt of the person's.
    @Test @MainActor func inboxNoticeNeitherQueuesNorPauses() throws {
        let retrying = try json(#"{"seq":5,"dir":"mux","kind":"queue_paused","msg":{"turnId":"t","held":["n1"],"retrying":["n1"]}}"#)
        #expect(records.map(retrying) == [])
        let mixed = try json(#"{"seq":6,"dir":"mux","kind":"queue_paused","msg":{"turnId":"t","held":["n1","p2"],"retrying":["n1"]}}"#)
        #expect(records.map(mixed) == [.queuePaused(true, reason: nil)])
        let notice = try json(#"{"seq":7,"dir":"mux","kind":"queued","msg":{"promptId":"n1","text":"[inbox] New messages from other agents in 3 threads.","_meta":{"provenance":{"kind":"inbox_notice","noticeId":"n1","threads":[]}}}}"#)
        #expect(records.map(notice) == [])
    }

    /// Aziz, 2026-12-05: three "[notice from acpmux · WARN] Background…" chips with a clock and an
    /// X sat over the composer, as if he had queued them. A background command's end that acpmux
    /// sends the chat (`bg-done-<task>`, hub/bg_notify.rs) waits behind the running turn; the Mac
    /// draws nothing for it until its turn takes it (direct.ts `bgDoneNotice`), and nor does the
    /// phone. A prompt of the person's still queues.
    @Test @MainActor func aBackgroundCommandsEndIsNoQueuedPrompt() throws {
        let end = try json(#"""
        {"seq":8,"dir":"mux","kind":"queued","msg":{"promptId":"bg-done-bg-0123abcd","text":"[notice from acpmux \u00b7 WARN] Background command finished: make test (exit 2)\nFAIL","position":0,"_meta":{"provenance":{"kind":"notice","bgTaskId":"bg-0123abcd","notice":{"sender":"acpmux","severity":"warn","title":"Background command finished: make test (exit 2)"}}}}}
        """#)
        #expect(records.map(end) == [])
        // Without its provenance (a relay that dropped it) it is still the background end.
        let bare = try json(#"{"seq":9,"dir":"mux","kind":"queued","msg":{"promptId":"bg-done-bg-9","text":"[notice from acpmux] Background command finished: x (exit 0)","position":1}}"#)
        #expect(records.map(bare) == [])
        let mine = try json(#"{"seq":10,"dir":"mux","kind":"queued","msg":{"promptId":"p-2","text":"then open a PR","position":0}}"#)
        #expect(records.map(mine) == [.queued(text: "then open a PR", promptId: "p-2", position: 0)])
    }

    /// Aziz, 2026-12-06: once a background command's end runs as the agent's turn, the Mac draws
    /// one line, "Background task failed: make test · Exit 2" (direct.ts `bgDoneStarted`); the
    /// phone drew acpmux's notice as an incoming card. Its prompt is the end, never a card.
    @Test func aBackgroundCommandsEndThatRunsIsItsLineNotACard() throws {
        let ran = try json(#"""
        {"seq":12,"dir":"mux","kind":"user_message","msg":{"turnId":"t9","promptId":"bg-done-bg-0123abcd","text":"[notice from acpmux · WARN] Background command finished: make test (exit 2)\nTask bg-0123abcd: make test\nFAIL","_meta":{"provenance":{"kind":"notice","bgTaskId":"bg-0123abcd","bgTaskDescription":"make test","notice":{"sender":"acpmux","severity":"warn","title":"Background command finished: make test (exit 2)","outcome":"failed"}}}}}
        """#)
        let events = records.map(ran)
        #expect(events.contains(.backgroundEnd(turnId: "t9", end: AgentBackgroundEnd(task: "make test", failed: true, exit: 2))))
        #expect(!events.contains { if case .promptFrom = $0 { true } else { false } }, "no card from acpmux")
        #expect(events.contains { if case .userMessage(_, "bg-done-bg-0123abcd", "t9", _, _) = $0 { true } else { false } })
        // Another notice from acpmux still draws as its card.
        let other = try json(#"""
        {"seq":13,"dir":"mux","kind":"user_message","msg":{"turnId":"t10","promptId":"n-1","text":"[notice from acpmux] Lane merged","_meta":{"provenance":{"kind":"notice","notice":{"sender":"acpmux","severity":"info","title":"Lane merged"}}}}}
        """#)
        #expect(records.map(other).contains { if case .promptFrom = $0 { true } else { false } })
    }

    @Test func userMessageLeavesOutTheVideoFrames() throws {
        let user = try json(#"""
        {"seq":4,"dir":"mux","kind":"user_message","msg":{"turnId":"t","promptId":"p","text":"what happens here?\nFrames from the video clip.mov (0:08, 640×360), in order, at: 0:01.0.\nclip.mov frame at 0:01.0","images":[{"id":"img1","name":"clip.mov frame at 0:01.0"},{"id":"img2","name":"photo.png"}]}}
        """#)
        guard case .userMessage(let text, _, _, let attachments, _)? = records.map(user).first else { Issue.record("no user message"); return }
        #expect(text == "what happens here?")
        #expect(attachments.map(\.recordedImageID) == ["img2"])
    }

    /// Leo, 2026-11-04: "i can neither preview a vid in place nor have it pop up anymore :(" and
    /// 2026-10-25: "also why dont we have previews of videos we should". A video a prompt sent (this
    /// phone's after a reload, or the Mac's) comes back from its record: its frames note gives its
    /// name, length and size, its link its path on the Mac, and its first frame its poster.
    @Test func userMessageRebuildsItsSentVideo() throws {
        let user = try json(#"""
        {"seq":4,"dir":"mux","kind":"user_message","msg":{"turnId":"t","promptId":"p","text":"what happens here?\nFrames from the video clip.mov (0:08, 640×360), in order, at: 0:01.0, 0:05.0.\nclip.mov frame at 0:01.0\nclip.mov frame at 0:05.0","images":[{"id":"img1","name":"clip.mov frame at 0:01.0"},{"id":"img3","name":"clip.mov frame at 0:05.0"},{"id":"img2","name":"photo.png"}],"inlineParts":[{"kind":"text","text":"what happens here?"},{"kind":"file","name":"clip.mov","uri":"file:///Users/me/Movies/my%20clip/clip.mov","mimeType":"video/quicktime"},{"kind":"text","text":"Frames from the video clip.mov (0:08, 640×360), in order, at: 0:01.0, 0:05.0."},{"kind":"text","text":"clip.mov frame at 0:01.0"},{"kind":"image","id":"img1","name":"clip.mov frame at 0:01.0","mimeType":"image/jpeg"},{"kind":"text","text":"clip.mov frame at 0:05.0"},{"kind":"image","id":"img3","name":"clip.mov frame at 0:05.0","mimeType":"image/jpeg"},{"kind":"image","id":"img2","name":"photo.png","mimeType":"image/png"}]}}
        """#)
        guard case .userMessage(let text, _, _, let attachments, _)? = records.map(user).first else { Issue.record("no user message"); return }
        #expect(text == "what happens here?")
        #expect(attachments.map(\.name) == ["photo.png", "clip.mov"])
        let video = try #require(attachments.last)
        #expect(video.kind == .file)
        #expect(video.video?.durationMs == 8_000)
        #expect(video.video?.width == 640 && video.video?.height == 360)
        // Its path on the Mac (the preview reads it over `file-preview`) and its first frame as its poster.
        #expect(video.macPath == "/Users/me/Movies/my clip/clip.mov")
        #expect(video.posterID == "img1")
        #expect(video.picture?.recordedImageID == "img1")
    }

    /// A video linked with no frames note (its frames were never read) stays a chip that opens it.
    @Test func userMessageKeepsAVideoLinkWithoutFrames() throws {
        let user = try json(#"""
        {"seq":4,"dir":"mux","kind":"user_message","msg":{"turnId":"t","promptId":"p","text":"look","inlineParts":[{"kind":"text","text":"look"},{"kind":"file","name":"clip.mp4","uri":"file:///w/clip.mp4"},{"kind":"file","name":"notes.txt","uri":"file:///w/notes.txt"}]}}
        """#)
        guard case .userMessage(_, _, _, let attachments, _)? = records.map(user).first else { Issue.record("no user message"); return }
        #expect(attachments.map(\.name) == ["clip.mp4"])
        #expect(attachments.first?.video == nil)
        #expect(attachments.first?.macPath == "/w/clip.mp4")
    }

    @Test @MainActor func videoGoesAsItsLinkThenItsFrames() {
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0])
        let video = AgentAttachment(id: "v", kind: .file, name: "clip.mov", fileURL: URL(fileURLWithPath: "/tmp/clip.mov"), byteCount: 900,
                                    video: AgentVideo(durationMs: 8_000, width: 640, height: 360, frames: [.init(atMs: 1_000, jpeg: jpeg)]))
        let blocks = AcpmuxSessionSource.promptBlocks(text: "what happens?", attachments: [video], uploaded: ["v": "/w/.cmux/attachments/clip.mov"])
        #expect(blocks.map { $0["type"]?.stringValue } == ["text", "resource_link", "text", "text", "image"])
        #expect(blocks[1]["uri"]?.stringValue == "file:///w/.cmux/attachments/clip.mov")
        #expect(blocks[2]["text"]?.stringValue == "Frames from the video clip.mov (0:08, 640×360), in order, at: 0:01.0.")
        #expect(blocks[3]["text"]?.stringValue == "clip.mov frame at 0:01.0")
        #expect(blocks[4]["name"]?.stringValue == "clip.mov frame at 0:01.0")
        #expect(blocks[4]["data"]?.stringValue == jpeg.base64EncodedString())
    }

    @Test @MainActor func smallPDFGoesAsADocument() {
        let pdf = Data("%PDF-1.7\n%%EOF".utf8)
        let attachment = AgentAttachment(id: "d", kind: .file, name: "brief.pdf", data: pdf)
        let blocks = AcpmuxSessionSource.promptBlocks(text: "summarize", attachments: [attachment])
        #expect(blocks.count == 2)
        #expect(blocks[1] == .object(["type": .string("document"), "mimeType": .string("application/pdf"),
                                      "data": .string(pdf.base64EncodedString()), "name": .string("brief.pdf")]))
        // Not a PDF's bytes, or past the cap: it goes as a link to its uploaded copy.
        #expect(AcpmuxSessionSource.documentData(AgentAttachment(kind: .file, name: "fake.pdf", data: Data("hello".utf8))) == nil)
        let large = AgentAttachment(kind: .file, name: "big.pdf", data: Data("%PDF".utf8) + Data(count: AgentAttachment.maxDocumentBytes))
        #expect(AcpmuxSessionSource.documentData(large) == nil)
    }

    @Test @MainActor func pdfsPastTheInlineBudgetGoAsLinks() {
        let pdf = { (id: String) in AgentAttachment(id: id, kind: .file, name: "\(id).pdf", data: Data("%PDF".utf8) + Data(count: 7 << 20)) }
        let attachments = [pdf("a"), pdf("b"), pdf("c")]
        #expect(AcpmuxSessionSource.inlineDocuments(attachments) == ["a", "b"])
        let blocks = AcpmuxSessionSource.promptBlocks(text: "", attachments: attachments, uploaded: ["c": "/w/c.pdf"])
        #expect(blocks.map { $0["type"]?.stringValue } == ["document", "document", "resource_link"])
    }

    @Test func statusReadsOnlyLabelsAndTheAuthSource() throws {
        let info = try json(#"""
        {"sessionId":"s-123","harness":"claude","cwd":"/Users/me/proj","model":"claude-opus-5-5",
         "configOptions":[{"id":"effort","currentValue":"medium"}],
         "agentInfo":{"version":"2.5.1","authSource":"Claude subscription","apiKey":"sk-secret","baseUrl":"https://router.example.com:8443/v1/x"},
         "usage":{"used":25000,"size":100000},
         "usageLimits":{"windows":[{"id":"session","usedPercent":12.4}]}}
        """#)
        let status = AcpmuxSessionSource.sessionStatus(info, macName: "Studio", fallbackHarness: "Claude")
        let fields = Dictionary(uniqueKeysWithValues: status.fields.map { ($0.label, $0.value) })
        #expect(status.harness == "claude")
        #expect(fields["Version"] == "2.5.1")
        #expect(fields["Session"] == "s-123")
        #expect(fields["CWD"] == "/Users/me/proj")
        #expect(fields["Host"] == "Studio")
        #expect(fields["Model"] == "claude-opus-5-5")
        #expect(fields["Effort"] == "medium")
        #expect(fields["Auth source"] == "Claude subscription")
        #expect(fields["Routing"] == "https://router.example.com:8443")
        #expect(fields["Settings"] == "Not reported")
        #expect(fields["Context"]?.hasPrefix("25%") == true)
        #expect(fields["Usage limits"] == "Session 12%")
        #expect(!status.copyText.contains("sk-secret"), "no other agentInfo value is ever shown")
    }
}
