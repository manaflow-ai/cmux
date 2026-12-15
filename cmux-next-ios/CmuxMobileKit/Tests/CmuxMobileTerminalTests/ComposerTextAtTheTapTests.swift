#if os(iOS)
import CmuxMobileArtifacts
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileTerminal

/// A send with attachments: the text at the tap goes with them. While they upload, the text stays
/// in the composer beside them (Aziz, 2026-12-15) and the field takes no edits, so nothing typed
/// meanwhile goes out inside the paste or is cleared with it (pair run V9, #82030: a key typed
/// beside an upload was lost). Sent, both clear together; failed, both stay for a retry.
@MainActor @Suite struct ComposerTextAtTheTapTests {
    final class StubSession: TerminalSession {
        let programName = "zsh"
        let isAlternateScreen = false
        func start(_ handler: @escaping @MainActor (TerminalSessionEvent) -> Void) {}
        func send(_ bytes: Data) {}
        func resize(columns: Int, rows: Int) {}
        func stop() {}
    }

    /// An upload the test lets finish (or fail) when it chooses. On the main actor, as the model's uploader is.
    @MainActor final class Gate {
        private var waiting: CheckedContinuation<Void, any Error>?
        private(set) var started = false
        func wait() async throws {
            started = true
            try await withCheckedThrowingContinuation { waiting = $0 }
        }
        func open() { waiting?.resume(); waiting = nil }
        func fail() { waiting?.resume(throwing: CancellationError()); waiting = nil }
    }

    private func model(_ gate: Gate) -> TerminalModel {
        let model = TerminalModel(session: StubSession(), artifactSource: MockArtifactSource(), title: "tap")
        model.ingest(.connection(.attached))
        model.uploader = { _, name in
            try await gate.wait()
            return "/tmp/" + name
        }
        model.addAttachment(ComposerAttachment(kind: .file, name: "build.log", data: Data(repeating: 0x61, count: 64)))
        return model
    }

    private func settle(_ model: TerminalModel) async {
        for _ in 0..<10_000 where model.isUploading { await Task.yield() }
    }

    private func started(_ gate: Gate) async {
        for _ in 0..<10_000 where !gate.started { await Task.yield() }
    }

    /// Aziz, 2026-12-15: "tapping send loads the spinner and clears the text content while it
    /// sends but keeps the attachments shown. it should keep the text as well while it's being sent".
    @Test func theTextStaysInTheComposerWhileItSends() async {
        let gate = Gate()
        let model = model(gate)
        model.composerText = "look at this"
        model.send()
        await started(gate)
        #expect(model.isUploading)
        #expect(model.composerLocked, "the field takes no edits while the text is on its way")
        #expect(model.composerText == "look at this", "the text stays with its attachments while they send")
        #expect(model.attachments.count == 1)
        gate.open()
        await settle(model)
        #expect(!model.isUploading)
        #expect(model.composerText.isEmpty, "sent: the text and the attachments go together")
        #expect(model.attachments.isEmpty)
    }

    /// A key that reached the field before its lock did (the Send tap's own frame) is not part of
    /// the send: it stays, and the text that went does not go again with the next Send.
    @Test func aKeyThatBeatTheLockStaysAndTheSentTextGoes() async {
        let gate = Gate()
        let model = model(gate)
        model.composerText = "look at this"
        model.send()
        await started(gate)
        model.composerText += "x"
        gate.open()
        await settle(model)
        #expect(model.composerText == "x")
        #expect(!model.composerLocked)
    }

    @Test func aFailedUploadKeepsTheTextAndTheAttachments() async {
        let gate = Gate()
        let model = model(gate)
        model.composerText = "look at this"
        model.send()
        await started(gate)
        gate.fail()
        await settle(model)
        #expect(model.attachmentError != nil)
        #expect(model.composerText == "look at this", "nothing was sent: the draft is still there to retry")
        #expect(model.attachments.count == 1)
        #expect(!model.composerLocked, "failed: the field is the person's again")
    }

    @Test func theTextOnItsWayIsStillTheDraftOnDisk() async {
        let gate = Gate()
        let model = model(gate)
        model.composerText = "look at this"
        model.send()
        await started(gate)
        #expect(model.draftToKeep == "look at this", "an app closed under the upload keeps the text")
        gate.open()
        await settle(model)
        #expect(model.draftToKeep.isEmpty)
    }

    @Test func aSendWithoutAttachmentsStillEmptiesTheComposerAtOnce() {
        let model = TerminalModel(session: StubSession(), artifactSource: MockArtifactSource(), title: "tap")
        model.ingest(.connection(.attached))
        model.composerText = "ls"
        model.send()
        #expect(model.composerText.isEmpty, "a text-only send has no spinner: it goes at the tap")
    }
}
#endif
