import CmuxNextCloud
import CmuxNextCloudUI
import Testing

@Suite struct SSHChatMoveStringsTests {
    @Test func formatsSignedOutDaemonRefusalWithCommandAndNoRawPrefix() {
        let raw = "transfer.signed_out: Claude Code is not signed in on studio: sign in on studio first (`claude login` there), then move the chat. It runs there on that machine's own login; no login is copied from here. (no Claude Code login on this machine)"
        let formatted = SSHChatMoveStrings.message(.failed(raw), target: "studio")
        #expect(!formatted.contains("transfer.signed_out"))
        #expect(formatted.contains("Claude Code"))
        #expect(formatted.contains("studio"))
        #expect(formatted.contains("`claude login`"))
        #expect(!formatted.contains("(no Claude Code login on this machine)"))
    }

    @Test func formatsSignedOutWithoutCommandAndWrappedPrefix() {
        let raw = "rpc error -32000: transfer.signed_out: Codex is not signed in on dev-box: sign in on dev-box first, then move the chat."
        let formatted = SSHChatMoveStrings.formatFailure(raw, target: "dev-box")
        #expect(!formatted.contains("transfer.signed_out"))
        #expect(!formatted.contains("rpc error"))
        #expect(formatted.contains("Codex"))
        #expect(formatted.contains("dev-box"))
        #expect(formatted.contains("Sign in there"))
    }

    @Test func formatsTransferAuthSignedOutAndExpired() {
        let signedOut = #"transfer.auth: harness "codex" is signed out on this machine (run `codex login` on that machine; session move never copies OAuth tokens)"#
        let msgOut = SSHChatMoveStrings.message(.failed(signedOut), target: "cloud-dev")
        #expect(!msgOut.contains("transfer.auth"))
        #expect(msgOut.contains("Codex"))
        #expect(msgOut.contains("cloud-dev"))
        #expect(msgOut.contains("`codex login`"))

        let expired = #"preflight: transfer.auth: harness "claude" is expired on this machine (run `claude login` on that machine; session move never copies OAuth tokens)"#
        let msgExpired = SSHChatMoveStrings.message(.failed(expired), target: "cloud-dev")
        #expect(!msgExpired.contains("transfer.auth"))
        #expect(msgExpired.contains("Claude Code"))
        #expect(msgExpired.contains("expired"))
        #expect(msgExpired.contains("cloud-dev"))
        #expect(msgExpired.contains("`claude login`"))

        let noTarget = SSHChatMoveStrings.message(.failed(expired), target: "auto")
        #expect(noTarget.contains("that machine"))
        #expect(!noTarget.contains("auto"))
    }

    @Test func formatsCarriedLoginAndAuthRefusalCodes() {
        let carried = SSHChatMoveStrings.formatFailure("transfer.carried_login: this machine runs a moved chat on its own sign-in")
        #expect(!carried.contains("transfer.carried_login"))
        #expect(carried.contains("own sign-in"))

        #expect(!SSHChatMoveStrings.refusal("transfer.signed_out").contains("transfer.signed_out"))
        #expect(!SSHChatMoveStrings.refusal("transfer.auth").contains("transfer.auth"))
        #expect(SSHChatMoveStrings.refusal("conflicting_options").contains("conflict"))
        #expect(SSHChatMoveStrings.refusal("wake_failed").contains("wake"))
    }

    @Test func preservesUnrelatedFailuresAndFormatsProgressCopy() {
        #expect(SSHChatMoveStrings.message(.failed("disk full on target")) == "disk full on target")
        #expect(SSHChatMoveStrings.message(.failed("   ")) == SSHChatMoveStrings.failed)
        #expect(SSHChatMoveStrings.waking("cloud-dev") == "Waking cloud-dev…")
        #expect(SSHChatMoveStrings.moving("cloud-dev") == "Moving chat to cloud-dev…")
        #expect(SSHChatMoveStrings.moved("cloud-dev") == "Moved chat to cloud-dev")
        #expect(SSHChatMoveStrings.movingBatch(2, of: 4, to: "cloud-dev") == "Moving 2 of 4 chats to cloud-dev…")
        #expect(SSHChatMoveStrings.movedBatch(3, of: 3, to: "cloud-dev") == "Moved 3 chats to cloud-dev")
        #expect(SSHChatMoveStrings.movedBatch(2, of: 3, to: "cloud-dev") == "Moved 2 of 3 chats to cloud-dev")
        #expect(SSHChatMoveStrings.wakeFailed("cloud-dev") == "Could not wake cloud-dev.")
        #expect(SSHChatMoveStrings.pausedWakesOnMove == "Paused · wakes on move")
    }
}
