import Testing
@testable import CmuxMobileTerminal

/// Codex QA F1: Send must submit the prompt in Codex.
@Suite struct ComposerSubmitTests {
    @Test func aDraftIsOnePasteThenASeparateReturn() {
        let submit = ComposerSubmit(text: "write a 120 line python script", pressReturn: true)
        #expect(submit.steps == [.paste("write a 120 line python script"), .enter])
        #expect(submit.delaysEnter)
        #expect(ComposerSubmit.enterDelay > .zero)
    }

    @Test func aMultiLineDraftIsOnePaste() {
        let submit = ComposerSubmit(text: "line one\nline two\nline three", pressReturn: true)
        #expect(submit.steps == [.paste("line one\nline two\nline three"), .enter])
    }

    @Test func anEmptySendIsABareReturnAtOnce() {
        let submit = ComposerSubmit(text: "", pressReturn: true)
        #expect(submit.steps == [.enter])
        #expect(!submit.delaysEnter)
    }

    /// TUI live check (2026-10-21): in vim, Send with `:q` inserted `:q` as
    /// text. vim takes a bracketed paste as text even in normal mode. In a
    /// full-screen app a one-line draft is typed, like keys; Return follows.
    @Test func aFullScreenAppGetsAOneLineDraftTyped() {
        let submit = ComposerSubmit(text: ":q", pressReturn: true, fullScreenApp: true)
        #expect(submit.steps == [.type(":q"), .enter])
        #expect(submit.delaysEnter)
        // Past an agent's paste-burst window (Codex QA F1), longer than after a paste.
        #expect(submit.enterWait == ComposerSubmit.typedEnterDelay)
        #expect(ComposerSubmit.typedEnterDelay >= .milliseconds(200))
        #expect(ComposerSubmit(text: "ls", pressReturn: true).enterWait == ComposerSubmit.enterDelay)
        #expect(ComposerSubmit(text: "", pressReturn: true).enterWait == nil)
        // Several lines stay one paste (a block of text for the app).
        #expect(ComposerSubmit(text: "a\nb", pressReturn: true, fullScreenApp: true).steps == [.paste("a\nb"), .enter])
        // The shell and main-screen programs keep the paste.
        #expect(ComposerSubmit(text: ":q", pressReturn: true, fullScreenApp: false).steps == [.paste(":q"), .enter])
    }

    @Test func sendWithoutReturnOnlyPastes() {
        #expect(ComposerSubmit(text: "ls", pressReturn: false).steps == [.paste("ls")])
    }
}

/// Codex QA F1 re-check: Send with an image and text submits in one go.
@Suite struct ComposerAttachmentSubmitTests {
    @Test func pathsAndTextAreOnePasteThenReturn() {
        let submit = ComposerSubmit(attachmentPaths: ["/Users/a/.cmux/attachments/Photo 1.jpeg"], text: "what is in this image")
        #expect(submit.steps == [.paste("'/Users/a/.cmux/attachments/Photo 1.jpeg' what is in this image"), .enter])
        #expect(submit.delaysEnter)
    }

    @Test func pathsAloneAreInsertedWithoutReturn() {
        let submit = ComposerSubmit(attachmentPaths: ["/tmp/a.png", "/tmp/b c.png"], text: "")
        #expect(submit.steps == [.paste("/tmp/a.png '/tmp/b c.png' ")])
    }

    @Test func sendWithoutReturnNeverPressesReturn() {
        #expect(ComposerSubmit(attachmentPaths: ["/tmp/a.png"], text: "hi", pressReturn: false).steps == [.paste("/tmp/a.png hi")])
    }

    @Test func quotesOnlyWhatNeedsIt() {
        #expect(ComposerSubmit.shellQuoted("/tmp/a.png") == "/tmp/a.png")
        #expect(ComposerSubmit.shellQuoted("/tmp/it's.png") == "'/tmp/it'\\''s.png'")
    }
}

/// SPEC 10.2: the send circle is text plus Return; "when empty in TUI mode it sends a bare
/// Return". The classic-parity composer (2026-10-26) dimmed it whenever the draft was empty, so
/// over a coding agent's permission menu or "Press Enter to continue" the composer page had no
/// one-tap Return (T13, 2026-12-05: Claude Code's "Do you want to proceed?" sat unanswered).
@Suite struct ComposerSendActionTests {
    @Test func aDraftSends() {
        #expect(ComposerSendAction(draft: "ls", attachments: 0, fullScreenApp: false) == .send)
        #expect(ComposerSendAction(draft: "yes", attachments: 0, fullScreenApp: true) == .send)
    }

    @Test func attachmentsAloneSend() {
        #expect(ComposerSendAction(draft: "", attachments: 1, fullScreenApp: false) == .send)
        #expect(ComposerSendAction(draft: "", attachments: 2, fullScreenApp: true) == .send)
    }

    @Test func emptyOverAFullScreenAppIsABareReturn() {
        let action = ComposerSendAction(draft: "", attachments: 0, fullScreenApp: true)
        #expect(action == .bareReturn)
        #expect(action.isEnabled)
        // What it sends: Return alone, at once.
        #expect(ComposerSubmit(text: "", pressReturn: true, fullScreenApp: true).steps == [.enter])
    }

    /// At a shell prompt an empty send stays off (classic parity): a stray tap must not stack
    /// blank prompts; the key row's ⏎ is the bare Return there.
    @Test func emptyAtAShellPromptIsOff() {
        let action = ComposerSendAction(draft: "", attachments: 0, fullScreenApp: false)
        #expect(action == .none)
        #expect(!action.isEnabled)
    }
}

/// Aziz, 2026-12-15 (T97): "i shouldn't be able to send while there is media being uploaded, but i
/// prefer that instead of a spinner a disabled state ui is used for the send button."
@Suite struct ComposerSendLookTests {
    private let empty = ComposerSendLook(action: .none, waiting: false, uploading: false, failed: false)

    @Test func whileUploadingItIsTheArrowInTheDisabledLook() {
        let look = ComposerSendLook(action: .send, waiting: true, uploading: true, failed: false)
        #expect(look.glyph == .send, "the up-arrow, not a spinner")
        #expect(look.fill == .plain)
        #expect(!look.isEnabled)
        #expect(look.fill == empty.fill && look.glyph == empty.glyph, "the same look as a circle with nothing to send")
        #expect(look.label == .send)
        #expect(look.wait == .uploading, "VoiceOver says Send waits for the uploads")
    }

    @Test func whenTheUploadsLandItLightsUpWithTheSameGlyph() {
        let waiting = ComposerSendLook(action: .send, waiting: true, uploading: true, failed: false)
        let ready = ComposerSendLook(action: .send, waiting: false, uploading: false, failed: false)
        #expect(ready.isEnabled)
        #expect(ready.fill == .accent)
        #expect(ready.glyph == waiting.glyph, "only the fill and ink change: nothing in the circle moves")
        #expect(ready.wait == .none)
    }

    @Test func aFailedUploadStillHoldsSend() {
        let look = ComposerSendLook(action: .send, waiting: true, uploading: false, failed: false)
        #expect(!look.isEnabled)
        #expect(look.fill == .plain)
        #expect(look.wait == .uploadFailed)
        let refused = ComposerSendLook(action: .send, waiting: true, uploading: false, failed: true)
        #expect(!refused.isEnabled)
        #expect(refused.glyph == .failed && refused.label == .sendFailed)
    }

    @Test func aDraftWithNothingUploadingSends() {
        let look = ComposerSendLook(action: .send, waiting: false, uploading: false, failed: false)
        #expect(look.isEnabled && look.fill == .accent && look.label == .send)
        let bare = ComposerSendLook(action: .bareReturn, waiting: false, uploading: false, failed: false)
        #expect(bare.glyph == .bareReturn && bare.label == .bareReturn && bare.isEnabled)
        #expect(!empty.isEnabled && empty.fill == .plain)
    }
}
