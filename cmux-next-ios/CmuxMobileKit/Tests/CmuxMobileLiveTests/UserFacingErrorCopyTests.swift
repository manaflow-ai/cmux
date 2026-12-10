import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// The link, acpmux and service errors read as sentences: no codes, no type names,
/// no HTTP numbers. LinkController's status-line fragments come from the same table.
@Suite struct UserFacingErrorCopyTests {
    @Test func linkErrorsSayWhatHappenedAndWhatToDo() {
        #expect(LinkError(code: "timeout", message: "").errorDescription == LinkError.timeoutSentence)
        #expect(LinkError(code: "offline", message: "").errorDescription
            == "Your Mac isn't connected. Open cmux on your Mac, then try again.")
        #expect(LinkError(code: LinkError.unauthorized, message: "Token Refused by edge").errorDescription
            == "Your session expired. Sign in again.")
        // The Mac's own sentence wins; a code-like message never shows.
        #expect(LinkError(code: "offline", message: "Connection changed. Try again.").errorDescription
            == "Connection changed. Try again.")
        #expect(LinkError(code: "attach", message: "terminal_not_found").errorDescription
            == "Something went wrong talking to your Mac. Try again.")
        // A timeout's raw message is a diagnostic, never shown, however it reads.
        for code in ["timeout", "reply_timeout", "write_timeout"] {
            #expect(LinkError(code: code, message: "The Mac took a while. Retry.").errorDescription == LinkError.timeoutSentence)
            #expect(LinkError(code: code, message: "The Mac took a while. Retry.").displayReason == LinkError.timeoutReason)
        }
        let bridged = (LinkError(code: "timeout", message: "") as any Error).localizedDescription
        #expect(!bridged.contains("LinkError") && !bridged.contains("error 1"))
    }

    @Test func statusLineFragmentsKeepTheirWordsAndNeverACode() {
        #expect(LinkController.reason(LinkError(code: "timeout", message: "")) == LinkError.timeoutReason)
        #expect(LinkController.reason(LinkError(code: "offline", message: "")) == "the Mac is offline")
        #expect(LinkController.reason(LinkError(code: "not_admitted", message: "")) == "the Mac refused this phone")
        #expect(LinkController.reason(LinkError(code: "eof", message: "")) == "the connection to the Mac failed")
        #expect(LinkController.reason(LinkError(code: "no-link", message: "Not connected to the Mac")) == "Not connected to the Mac")
        struct Opaque: Error {}
        #expect(LinkController.reason(Opaque()) == "the connection to the Mac failed")
    }

    /// Aziz, 2026-12-05: "reconnecting to mac should start with capital R". A link failure the chat
    /// says on its own (its top notice, a send that came back) is the sentence-case line naming the
    /// chat's Mac; inside another sentence it stays the lower-case fragment.
    @MainActor @Test func linkFailuresSaidOnTheirOwnStartWithACapital() {
        let timeout = LinkError(code: "timeout", message: "no reply to _acpmux/attach")
        #expect(AcpmuxSessionSource.message(timeout, macName: "Studio Mac") == "Reconnecting to Studio Mac…")
        #expect(AcpmuxSessionSource.message(timeout) == "Reconnecting to your Mac…")
        #expect(AcpmuxSessionSource.reason(timeout) == "reconnecting to the Mac")
        let offline = LinkError(code: "offline", message: "Not connected to the Mac")
        #expect(AcpmuxSessionSource.message(offline, macName: "Studio Mac") == "Studio Mac is offline")
        #expect(AcpmuxSessionSource.reason(offline) == "the Mac is offline")
        #expect(LinkController.line(LinkError(code: "eof", message: "")) == "Couldn't connect to your Mac")
        #expect(LinkController.line(LiveAPI.Failure(status: 401, code: "unauthorized", message: ""))
            == "Your session expired. Sign in again.")
        struct Opaque: Error {}
        #expect(LinkController.line(Opaque(), macName: "Studio Mac") == "Couldn't connect to Studio Mac")
        // A refusal's own words are the same in both forms.
        typealias RPC = AcpmuxConnection.RPCError
        #expect(AcpmuxSessionSource.reason(RPC(code: -32000, message: "model unavailable", reason: nil)) == "model unavailable")
        #expect(AcpmuxSessionSource.message(RPC(code: -32000, message: "model unavailable", reason: nil), macName: "Studio Mac")
            == "model unavailable")
    }

    @Test func pairingRefusalsNeverShowARawMessage() {
        #expect(LinkPairing.refusalText(LinkError(code: "pairing", message: "bad_key")) == "the connection to the Mac failed")
        #expect(LinkPairing.refusalText(LinkError(code: "busy", message: "")) == "the Mac is already pairing this iPhone")
    }

    @MainActor @Test func rpcErrorsSayTheReasonOrTheMacsSentence() {
        typealias RPC = AcpmuxConnection.RPCError
        #expect(RPC(code: -32000, message: "x", reason: "trust.pending").errorDescription == "This folder isn't trusted for agents yet.")
        // A refusal of the Mac's own remote rules says the Mac's sentence as it comes (T45): the
        // phone adds no "on the Mac" copy of its own.
        #expect(RPC(code: -32000, message: "Full access is off for this device: turn it on for this device in Settings > Devices on the Mac",
                    reason: "remote.full_access_required").errorDescription
            == "Full access is off for this device: turn it on for this device in Settings > Devices on the Mac")
        #expect(RPC(code: -32004, message: "no pending permission p1", reason: nil).errorDescription == "Already answered on your Mac.")
        #expect(RPC(code: 0, message: "Not connected to your Mac", reason: nil).errorDescription == "Not connected to your Mac")
        #expect(RPC(code: -32603, message: "internal error", reason: nil).errorDescription == "Your Mac couldn't do that. Try again.")
        #expect(RPC(code: -32000, message: "paced", reason: "list.paced", retryAfterMs: 500).errorDescription
            == "Your Mac is busy. Try again in a moment.")
        // In the chat, an agent's own refusal says what is wrong; a dump never shows.
        #expect(AcpmuxSessionSource.message(RPC(code: -32000, message: "model unavailable", reason: nil)) == "model unavailable")
        #expect(AcpmuxSessionSource.message(RPC(code: -32000, message: "LinkError(code: x)", reason: nil))
            == "Your Mac couldn't do that. Try again.")
        #expect(UserFacingError.message(RPC(code: -32603, message: "internal error", reason: nil)) == "Your Mac couldn't do that. Try again.")
    }

    @Test func serviceFailuresNeverShowAStatusOrACode() {
        typealias Failure = LiveAPI.Failure
        #expect(Failure(status: 401, code: "unauthorized", message: "token refresh failed").errorDescription
            == "Your session expired. Sign in again.")
        #expect(Failure(status: 503, code: "http_503", message: "<html>Bad Gateway</html>").errorDescription
            == "The cmux service isn't available right now. Try again in a moment.")
        #expect(Failure(status: 429, code: "rate_limited", message: "").errorDescription == "Too many requests. Wait a moment and try again.")
        #expect(Failure(status: 403, code: "not_member", message: "You're not a member of this team.").errorDescription
            == "You're not a member of this team.")
        #expect(Failure(status: 403, code: "not_member", message: "no").errorDescription == "You don't have access to that.")
        #expect(Failure(status: 0, code: "bad_reply", message: "no Macs in the reply").errorDescription
            == "The cmux service couldn't do that. Try again in a moment.")
    }
}
