#if os(iOS)
import CmuxMobileAuth
import StackAuth
import Testing

@MainActor
@Suite struct EmailCodeErrorTests {
    @Test func rejectedCodesExplainHowToRecover() {
        let messages = [
            "VERIFICATION_CODE_ERROR": "Check the code and try again.",
            "VERIFICATION_CODE_NOT_FOUND": "Check the code and try again.",
            "invalid_otp": "Check the code and try again.",
            "VERIFICATION_CODE_EXPIRED": "This code expired. Request a new one.",
            "OTP_EXPIRED": "This code expired. Request a new one.",
            "VERIFICATION_CODE_ALREADY_USED": "This code was already used. Request a new one.",
            "VERIFICATION_CODE_MAX_ATTEMPTS_REACHED": "Too many attempts. Request a new code.",
        ]
        for (code, expected) in messages {
            let error = StackAuthError(code: code, message: "Private backend details")
            #expect(CmuxMobileAuthModel.message(for: error) == expected, "\(code)")
        }
    }

    @Test func unrelatedFailuresDoNotExposeBackendDetailsOrSuggestAnEmailRetry() {
        let mfa = StackAuthError(code: "INVALID_TOTP_CODE", message: "Private backend details")
        #expect(CmuxMobileAuthModel.message(for: mfa) == "Something went wrong. Try again.")
        #expect(CmuxMobileAuthModel.message(for: CancellationError()) == nil)
    }
}
#endif
