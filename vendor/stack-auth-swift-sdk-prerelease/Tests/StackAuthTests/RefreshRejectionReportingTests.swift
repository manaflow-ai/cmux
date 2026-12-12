import Foundation
import Testing
@testable import StackAuth

@Suite(.serialized) struct RefreshRejectionReportingTests {
    @Test func oauthErrorNamesTheRejection() {
        let rejection = StackAuthRefreshRejection.classify(
            statusCode: 400, contentType: "application/json", knownErrorHeader: nil,
            data: Data(#"{"error":"invalid_grant","error_description":"refresh token is invalid"}"#.utf8)
        )
        #expect(rejection == StackAuthRefreshRejection(statusCode: 400, reason: "invalid_grant"))
    }

    @Test func knownErrorHeaderWinsOverBodyFields() {
        let rejection = StackAuthRefreshRejection.classify(
            statusCode: 401, contentType: "application/json",
            knownErrorHeader: "REFRESH_TOKEN_NOT_FOUND_OR_EXPIRED",
            data: Data(#"{"code":"OTHER","error":"invalid_grant"}"#.utf8)
        )
        #expect(rejection?.reason == "REFRESH_TOKEN_NOT_FOUND_OR_EXPIRED")
    }

    @Test func jsonWithoutCodeIsStillARejection() {
        let rejection = StackAuthRefreshRejection.classify(
            statusCode: 401, contentType: nil, knownErrorHeader: nil, data: Data("{}".utf8)
        )
        #expect(rejection == StackAuthRefreshRejection(statusCode: 401, reason: "unknown"))
    }

    @Test func reasonIsSanitizedAndBounded() {
        let rejection = StackAuthRefreshRejection.classify(
            statusCode: 400, contentType: "application/json", knownErrorHeader: nil,
            data: Data(#"{"error":"bad grant\n<script>"}"#.utf8)
        )
        #expect(rejection?.reason == "badgrantscript")
    }

    @Test(arguments: [
        ("text/html", "<html><body>Bad Request</body></html>"),
        (nil, "Bad Request"),
        ("application/json", "not json"),
    ] as [(String?, String)])
    func nonJSONAnswerIsNotARejection(contentType: String?, body: String) {
        #expect(StackAuthRefreshRejection.classify(
            statusCode: 400, contentType: contentType, knownErrorHeader: nil, data: Data(body.utf8)
        ) == nil)
    }

    @Test func rejectionIsReportedBeforeTheSessionIsCleared() async {
        let observer = RecordingRejectionObserver()
        StackAuthRefreshRejectionReporting.setObserver(observer)
        defer { StackAuthRefreshRejectionReporting.setObserver(nil) }
        let store = MemoryTokenStore()
        await store.setTokens(accessToken: "expired", refreshToken: "rejection-report-session")
        let owner = TokenRefreshCoordinator()
        let rejection = StackAuthRefreshRejection(statusCode: 400, reason: "invalid_grant")
        let pair = await owner.resolve(
            store: store, refreshToken: "rejection-report-session", accessToken: "expired",
            clock: .system, timeoutNanoseconds: 30_000_000_000
        ) { .definitivelyRejected(rejection) }
        #expect(pair.refreshToken == nil)
        #expect(await store.getStoredRefreshToken() == nil)
        #expect(observer.rejections.contains(rejection))
    }
}

final class RecordingRejectionObserver: StackAuthRefreshRejectionObserver, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [StackAuthRefreshRejection] = []

    var rejections: [StackAuthRefreshRejection] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func stackAuthRefreshTokenRejected(_ rejection: StackAuthRefreshRejection) {
        lock.lock()
        recorded.append(rejection)
        lock.unlock()
    }

    func stackAuthRefreshNotFromTokenServer(statusCode: Int) {}
}
