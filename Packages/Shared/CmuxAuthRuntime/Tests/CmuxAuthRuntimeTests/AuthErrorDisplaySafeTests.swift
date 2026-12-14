import Foundation
import StackAuth
import Testing
@testable import CmuxAuthRuntime

@Suite struct AuthErrorDisplaySafeTests {
    @Test func preservesRenderableStackCodes() {
        let preserved = [
            "SCHEMA_ERROR", "USER_EMAIL_ALREADY_EXISTS", "VERIFICATION_CODE_ERROR",
            "VERIFICATION_CODE_NOT_FOUND", "VERIFICATION_CODE_EXPIRED",
            "VERIFICATION_CODE_ALREADY_USED", "VERIFICATION_CODE_MAX_ATTEMPTS_REACHED",
            "INVALID_OTP", "OTP_EXPIRED", "RATE_LIMIT", "RATE_LIMITED",
            "EMAIL_PASSWORD_MISMATCH", "USER_NOT_FOUND",
            "PASSKEY_AUTHENTICATION_FAILED", "PASSKEY_WEBAUTHN_ERROR",
            "INVALID_TOTP_CODE",
            "OAUTH_PROVIDER_ACCOUNT_ID_ALREADY_USED_FOR_SIGN_IN",
            "INVALID_APPLE_CREDENTIALS", "OAUTH_ERROR", "MISSING_CODE",
            "PARSE_ERROR", "INVALID_RESPONSE", "INVALID_URL",
            "apple_signin_not_configured", "apple_signin_not_handled",
            "apple_signin_invalid_response", "apple_signin_failed",
            "apple_signin_not_interactive", "apple_signin_error",
        ]
        for code in preserved {
            // nil means "surface the original error unchanged".
            #expect(AuthError(displaySafe: StackAuthError(code: code, message: "message")) == nil)
        }
    }

    @Test func aRefusedRedirectSaysWhichAddressAndBackend() {
        let refused = StackAuthError(
            code: "REDIRECT_URL_NOT_WHITELISTED",
            message: "message",
            details: ["redirect_url": "https://cmux-staging.vercel.app/handler/sign-in?after_auth_return_to=x"]
        )
        let mapped = AuthError(displaySafe: refused, backend: "the development backend")
        #expect(mapped == .redirectNotAllowed(origin: "https://cmux-staging.vercel.app", backend: "the development backend"))
        #expect(mapped?.errorDescription
            == "This build's sign-in address isn't allowed on the development backend. (https://cmux-staging.vercel.app)")
        #expect(mapped?.failureDetail == "REDIRECT_URL_NOT_WHITELISTED")

        // The vendored SDK drops the details of this code: the URL the call sent names the origin.
        let typed = AuthError(
            displaySafe: StackAuthError(code: "REDIRECT_URL_NOT_WHITELISTED", message: "message"),
            backend: "cmux.com",
            redirectURL: "http://localhost:3000/auth/callback"
        )
        #expect(typed == .redirectNotAllowed(origin: "http://localhost:3000", backend: "cmux.com"))
        #expect(AuthError(displaySafe: StackAuthError(code: "REDIRECT_URL_NOT_WHITELISTED", message: "message"))?.errorDescription
            == "This build's sign-in address isn't allowed on this backend.")
    }

    @Test func passesThroughExistingAuthErrors() {
        #expect(AuthError(displaySafe: AuthError.offline) == .offline)
        #expect(AuthError(displaySafe: AuthError.invalidCode) == .invalidCode)
    }

    @Test func mapsOAuthCancellationToCancelled() {
        #expect(AuthError(displaySafe: StackAuthError(code: "oauth_cancelled", message: "cancelled")) == .cancelled)
    }

    @Test func anyErrorCaughtOnACancelledTaskMapsToCancelled() async {
        // URLSession-backed phases surface task cancellation as
        // URLError(.cancelled) or a wrapped Stack transport error rather than
        // CancellationError. The mapping runs in the cancelled flow's own
        // catch, so on a cancelled task those shapes are the cancellation,
        // not a failure to render as the generic/network error.
        let task = Task { () -> [AuthError?] in
            // Park until cancelled (sleep resumes by throwing on cancel).
            try? await Task.sleep(for: .seconds(3600))
            return [
                AuthError(displaySafe: URLError(.cancelled)),
                AuthError(displaySafe: StackAuthError(code: "network_error", message: "cancelled")),
            ]
        }
        task.cancel()
        let mapped = await task.value
        #expect(mapped == [.cancelled, .cancelled])
    }

    @Test func urlCancellationOnALiveTaskStaysNetworkError() {
        // Outside a cancelled flow, a cancelled URL load is just a transport
        // failure; only the flow's own cancellation goes silent.
        #expect(AuthError(displaySafe: URLError(.cancelled)) == .networkError)
    }

    @Test func mapsUnknownCodesToGenericServerError() {
        #expect(
            AuthError(displaySafe: StackAuthError(code: "UNEXPECTED", message: "raw server detail"))
                == .serverError(0, "auth_failed")
        )
    }

    @Test func mapsURLErrorsToNetworkError() {
        let urlError = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        #expect(AuthError(displaySafe: urlError) == .networkError)
    }

    @Test func mapsAuthTokenCodesToUnauthorized() {
        for code in ["UNAUTHORIZED", "INVALID_TOKEN", "TOKEN_EXPIRED"] {
            #expect(AuthError(displaySafe: StackAuthError(code: code, message: "x")) == .unauthorized)
        }
    }

    @Test func cachedSessionValidationClearsOnlyDefinitiveUnauthorized() {
        #expect(
            AuthError(displaySafe: StackAuthError(code: "UNAUTHORIZED", message: "expired"))?
                .cachedSessionValidationFailureAction == .clearSession
        )
        #expect(
            AuthError(displaySafe: StackAuthError(code: "INVALID_TOKEN", message: "invalid"))?
                .cachedSessionValidationFailureAction == .clearSession
        )
        #expect(
            AuthError(displaySafe: AuthError.networkError)?
                .cachedSessionValidationFailureAction == .preserveCachedSession
        )
        // Preserved (renderable) codes map to nil; the coordinator treats nil
        // as preserve-cached-session.
        #expect(AuthError(displaySafe: StackAuthError(code: "RATE_LIMIT", message: "try later")) == nil)
    }
}
