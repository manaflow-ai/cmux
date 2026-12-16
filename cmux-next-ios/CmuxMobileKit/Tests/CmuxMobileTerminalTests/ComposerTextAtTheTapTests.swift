#if os(iOS)
import CmuxMobileArtifacts
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileTerminal

/// Pair run V9 (2026-12-14, #82030): 80 keys typed beside an upload from the terminal composer
/// arrived 79 of 80 in 2 of 5 runs, the missing one being the key typed while Send was tapped.
/// A send with attachments read the composer's text only after the upload ended, then cleared
/// it: a key that reached the composer meanwhile went out inside the paste, or was cleared with
/// it. The text that goes is the text at the tap; what is typed after it stays in the composer.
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

    @Test func theTextThatGoesIsTheTextAtTheTap() async {
        let gate = Gate()
        let model = model(gate)
        model.composerText = "look at this"
        model.send()
        #expect(model.composerText.isEmpty, "the draft is taken at the tap, like a send without attachments")
        await started(gate)
        // A key lands in the composer while the file is on its way.
        model.composerText = "x"
        gate.open()
        await settle(model)
        #expect(!model.isUploading)
        #expect(model.composerText == "x", "what was typed after the tap is neither sent nor cleared")
        #expect(model.attachments.isEmpty)
    }

    @Test func aFailedUploadGivesTheTextBack() async {
        let gate = Gate()
        let model = model(gate)
        model.composerText = "look at this"
        model.send()
        await started(gate)
        gate.fail()
        await settle(model)
        #expect(model.attachmentError != nil)
        #expect(model.composerText == "look at this", "nothing was sent: the draft is the person's again")
        #expect(model.attachments.count == 1)
    }

    @Test func aFailedUploadPutsTheTextBackAheadOfWhatWasTypedSince() async {
        let gate = Gate()
        let model = model(gate)
        model.composerText = "look at this"
        model.send()
        await started(gate)
        model.composerText = "x"
        gate.fail()
        await settle(model)
        #expect(model.composerText == "look at thisx", "neither the draft nor the key typed since is lost")
    }

    @Test func theTextOnItsWayIsStillTheDraftOnDisk() async {
        let gate = Gate()
        let model = model(gate)
        model.composerText = "look at this"
        model.send()
        await started(gate)
        #expect(model.draftToKeep == "look at this", "an app closed under the upload keeps the text")
        model.composerText = "x"
        #expect(model.draftToKeep == "look at thisx")
        gate.open()
        await settle(model)
        #expect(model.draftToKeep == "x")
    }
}
#endif
