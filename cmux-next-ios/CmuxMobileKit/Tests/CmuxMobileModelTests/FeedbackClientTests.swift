import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import CmuxMobileModel

@Suite struct FeedbackClientTests {
    private let metadata = FeedbackAppMetadata(appVersion: "1.2.3", appBuild: "456",
                                               bundleIdentifier: "dev.cmux.mobile.test",
                                               osVersion: "iOS 27.2", localeIdentifier: "en-US")

    @Test func postsTheFeedbackRouteFields() throws {
        let client = FeedbackClient()
        let request = try client.makeRequest(email: "  you@example.com ", message: "\n The app is lovely. \n", metadata: metadata)
        #expect(request.url?.absoluteString == "https://cmux.com/api/feedback")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
        let contentType = try #require(request.value(forHTTPHeaderField: "Content-Type"))
        #expect(contentType.hasPrefix("multipart/form-data; boundary=Boundary-"))
        let body = try #require(request.httpBody).lossyText
        #expect(body.contains("name=\"email\"\r\n\r\nyou@example.com"))
        #expect(body.contains("name=\"message\"\r\n\r\nThe app is lovely."))
        #expect(body.contains("name=\"buildType\"\r\n\r\nios"))
        #expect(body.contains("name=\"appVersion\"\r\n\r\n1.2.3"))
        #expect(body.contains("name=\"appBuild\"\r\n\r\n456"))
    }

    @Test func acceptsOnlySuccessfulJsonResponses() async throws {
        let response = try #require(HTTPURLResponse(url: FeedbackClient.defaultEndpoint, statusCode: 200,
                                                    httpVersion: nil, headerFields: nil))
        let client = FeedbackClient(transport: { _ in
            (Data(#"{"ok":true}"#.utf8), response)
        })
        try await client.submit(email: "you@example.com", message: "Hello", metadata: metadata)
    }

    @Test func requiresAnAffirmativeReceipt() async throws {
        let response = try #require(HTTPURLResponse(url: FeedbackClient.defaultEndpoint, statusCode: 200,
                                                    httpVersion: nil, headerFields: nil))
        for payload in [#"{"ok":false}"#, #"{"ok":1}"#, ""] {
            let client = FeedbackClient(transport: { _ in (Data(payload.utf8), response) })
            await #expect(throws: FeedbackSubmissionError.invalidResponse) {
                try await client.submit(email: "you@example.com", message: "Hello", metadata: metadata)
            }
        }
    }

    @Test func matchesServerLimits() throws {
        let client = FeedbackClient()
        let full = String(repeating: "🙂", count: 2_000)
        _ = try client.makeRequest(email: "you@example.com", message: full)
        #expect(throws: FeedbackSubmissionError.messageTooLong) {
            try client.makeRequest(email: "you@example.com", message: full + "!")
        }
        #expect(throws: FeedbackSubmissionError.emptyMessage) {
            try client.makeRequest(email: "you@example.com", message: "  \n ")
        }
        #expect(!FeedbackClient.isValidEmail(String(repeating: "a", count: 320) + "@example.com"))
        #expect(!FeedbackClient.isValidEmail("a..b@example.com"))
    }

    @Test func reportsValidationAndServerFailures() async throws {
        let response = try #require(HTTPURLResponse(url: FeedbackClient.defaultEndpoint, statusCode: 429,
                                                    httpVersion: nil, headerFields: nil))
        let client = FeedbackClient(transport: { _ in
            return (Data(#"{"ok":false}"#.utf8), response)
        })
        await #expect(throws: FeedbackSubmissionError.invalidEmail) {
            try await client.submit(email: "nope", message: "Hello", metadata: metadata)
        }
        await #expect(throws: FeedbackSubmissionError.rejected(statusCode: 429)) {
            try await client.submit(email: "you@example.com", message: "Hello", metadata: metadata)
        }
    }
}

private extension Data {
    var lossyText: String { String(decoding: self, as: UTF8.self) }
}
