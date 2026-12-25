#if os(iOS)
import CmuxMobileArtifacts
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileTerminal

/// Pair run V9 (2026-12-14, #82030): 80 keys typed beside an upload from the terminal composer
/// arrived 79 of 80 in 2 of 5 runs, the missing one being the key typed while Send was tapped.
/// Attachments now upload as they are added (ChatGPT's composer, ``AttachmentUploads``) and Send
/// waits until each is on the Mac, so the send itself is one paste at the tap: the text that goes
/// is the text at the tap, and nothing typed after it is sent or cleared.
@MainActor @Suite struct ComposerTextAtTheTapTests {
    final class StubSession: TerminalSession {
        let programName = "zsh"
        let isAlternateScreen = false
        func start(_ handler: @escaping @MainActor (TerminalSessionEvent) -> Void) {}
        func send(_ bytes: Data) {}
        func resize(columns: Int, rows: Int) {}
        func stop() {}
    }

    /// An upload the test lets finish (or fail) when it chooses, reporting the progress it says.
    @MainActor final class Gate {
        private var waiting: CheckedContinuation<Void, any Error>?
        private(set) var started = 0
        private(set) var progress: LinkUpload.OnProgress?
        func wait() async throws {
            started += 1
            try await withCheckedThrowingContinuation { waiting = $0 }
        }
        func open() { waiting?.resume(); waiting = nil }
        func fail() { waiting?.resume(throwing: LinkUpload.Failure(code: "offline", message: "The connection dropped.")); waiting = nil }
        func remember(_ progress: @escaping LinkUpload.OnProgress) { self.progress = progress }
    }

    private func model(_ gate: Gate) -> TerminalModel {
        let model = TerminalModel(session: StubSession(), artifactSource: MockArtifactSource(), title: "tap")
        model.ingest(.connection(.attached))
        model.uploader = { _, name, progress in
            gate.remember(progress)
            try await gate.wait()
            return "/tmp/" + name
        }
        model.addAttachment(ComposerAttachment(kind: .file, name: "build.log", data: Data(repeating: 0x61, count: 64)))
        return model
    }

    private func started(_ gate: Gate, _ count: Int = 1) async {
        for _ in 0..<10_000 where gate.started < count { await Task.yield() }
    }

    private func settle(_ model: TerminalModel) async {
        for _ in 0..<10_000 where model.isUploading { await Task.yield() }
    }

    @Test func anAttachmentUploadsAsItIsAddedBeforeAnySend() async {
        let gate = Gate()
        let model = model(gate)
        await started(gate)
        #expect(gate.started == 1, "the upload started when the file was attached")
        #expect(model.isUploading)
        #expect(model.attachmentsBlockSend)
        gate.progress?(32, 64)
        for _ in 0..<1_000 where model.uploads.phase(model.attachments[0].id.uuidString)?.fraction != 0.5 { await Task.yield() }
        #expect(model.uploads.phase(model.attachments[0].id.uuidString)?.fraction == 0.5, "the chip's ring is the link's progress")
    }

    @Test func sendWaitsForTheUploadAndKeepsTheDraft() async {
        let gate = Gate()
        let model = model(gate)
        await started(gate)
        model.composerText = "look at this"
        model.send()
        #expect(model.composerText == "look at this", "nothing went: the draft stays while the file uploads")
        #expect(model.attachments.count == 1)
    }

    @Test func theTextThatGoesIsTheTextAtTheTap() async {
        let gate = Gate()
        let model = model(gate)
        await started(gate)
        gate.open()
        await settle(model)
        #expect(!model.attachmentsBlockSend)
        model.composerText = "look at this"
        model.send()
        #expect(model.composerText.isEmpty, "the draft went with the paths, at the tap")
        #expect(model.attachments.isEmpty)
        // A key that lands right after the tap stays in the composer.
        model.composerText = "x"
        for _ in 0..<200 { await Task.yield() }
        #expect(model.composerText == "x", "what was typed after the tap is neither sent nor cleared")
        #expect(model.draftToKeep == "x")
    }

    @Test func aFailedUploadHoldsSendUntilRetried() async {
        let gate = Gate()
        let model = model(gate)
        // Failures show at once and do not retry by themselves (AttachmentUploadsTests covers that).
        model.uploads.retryPolicy.quiet = .zero
        model.uploads.sleep = { _ in try await Task.sleep(for: .seconds(3600)) }
        await started(gate)
        gate.fail()
        await settle(model)
        let id = model.attachments[0].id
        #expect(model.uploads.phase(id.uuidString) == .failed(message: "The connection dropped."))
        model.composerText = "look at this"
        model.send()
        #expect(model.composerText == "look at this", "nothing was sent: the draft is still the person's")
        #expect(model.attachmentError != nil, "the page says to retry or remove it")
        model.retryUpload(id)
        await started(gate, 2)
        gate.open()
        await settle(model)
        model.send()
        #expect(model.composerText.isEmpty)
        #expect(model.attachments.isEmpty)
    }

    @Test func removingAnAttachmentStopsItsUpload() async {
        let gate = Gate()
        let model = model(gate)
        await started(gate)
        model.removeAttachment(model.attachments[0].id)
        #expect(!model.isUploading)
        #expect(!model.attachmentsBlockSend)
        #expect(model.uploads.phases.isEmpty)
    }

    @Test func anAttachmentAddedBeforeTheMacGoesOnceThePageHasOne() async {
        let model = TerminalModel(session: StubSession(), artifactSource: MockArtifactSource(), title: "tap")
        model.addAttachment(ComposerAttachment(kind: .file, name: "early.log", data: Data(count: 8)))
        let id = model.attachments[0].id.uuidString
        #expect(model.uploads.phase(id) == .waiting, "it waits for the Mac, retrying quietly")
        #expect(model.attachmentsBlockSend)
        model.uploader = { _, name, _ in "/tmp/" + name }
        for _ in 0..<1_000 where model.uploads.path(id) == nil { await Task.yield() }
        #expect(model.uploads.path(id) == "/tmp/early.log")
    }
}
#endif
