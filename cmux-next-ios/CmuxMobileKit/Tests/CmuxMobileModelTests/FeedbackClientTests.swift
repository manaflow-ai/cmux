import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import CmuxMobileModel

@Suite struct FeedbackClientTests {
    private let metadata = FeedbackAppMetadata(appVersion: "1.2.3", appBuild: "456",
                                               bundleIdentifier: "dev.cmux.mobile.test",
                                               osVersion: "iOS 27.2", deviceModel: "iPhone17,4",
                                               localeIdentifier: "en-US", pairedMacAppVersion: "1.2.0",
                                               connectionState: "Connected", recentErrorCodes: ["timeout"])

    @Test func usesTheInstalledBuildChannel() {
        #expect(FeedbackAppMetadata.buildType(for: "dev.cmux.mobile.example") == "ios-dev")
        #expect(FeedbackAppMetadata.buildType(for: "com.cmux.app") == "ios")
        #expect(FeedbackAppMetadata.buildType(for: "com.cmux.app.beta") == "ios-beta")
        #expect(FeedbackAppMetadata.buildType(for: "dev.cmux.app.internal") == "ios-internal")
    }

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
        #expect(body.contains("name=\"iosVersion\"\r\n\r\niOS 27.2"))
        #expect(body.contains("name=\"deviceModel\"\r\n\r\niPhone17,4"))
        #expect(body.contains("name=\"pairedMacAppVersion\"\r\n\r\n1.2.0"))
        #expect(body.contains("name=\"recentErrorCodes\"\r\n\r\ntimeout"))
    }

    @Test func postsImageAndVideoParts() throws {
        let image = FeedbackAttachment(data: Data([0xFF, 0xD8, 0xFF]), fileName: "screen.jpg", mimeType: "image/jpeg")
        let video = FeedbackAttachment(data: Data([0x00, 0x01, 0x02]), fileName: "clip.mov", mimeType: "video/quicktime")
        let request = try FeedbackClient().makeRequest(email: "you@example.com", message: "See these", metadata: metadata,
                                                       attachments: [image, video])
        let body = try #require(request.httpBody).lossyText
        #expect(body.contains("name=\"attachments\"; filename=\"screen.jpg\""))
        #expect(body.contains("Content-Type: image/jpeg"))
        #expect(body.contains("name=\"attachments\"; filename=\"clip.mov\""))
        #expect(body.contains("Content-Type: video/quicktime"))
    }

    @Test func sanitizesMultipartHeadersAndMetadataValues() throws {
        let unsafe = FeedbackAttachment(
            data: Data([1, 2, 3]),
            fileName: "screen\"\r\nX-Evil: yes\\.jpg",
            mimeType: "image/jpeg"
        )
        var unsafeMetadata = metadata
        unsafeMetadata.connectionState = "connected\r\nX-Evil: yes"
        let request = try FeedbackClient().makeRequest(
            email: "you@example.com",
            message: "See this",
            metadata: unsafeMetadata,
            attachments: [unsafe]
        )
        let body = try #require(request.httpBody).lossyText
        #expect(!body.contains("\r\nX-Evil:"))
        #expect(!body.contains("filename=\"screen\""))
        #expect(body.contains("filename=\"screenX-Evil: yes.jpg\""))
        #expect(body.contains("name=\"connectionState\"\r\n\r\nconnected X-Evil: yes"))
    }

    @Test func exposesTheSameAttachmentValidationUsedByTheComposer() throws {
        let valid = FeedbackAttachment(data: Data([1]), fileName: "screen.png", mimeType: "image/png")
        try FeedbackClient.validate([valid])
        let invalid = FeedbackAttachment(data: Data([1]), fileName: "notes.txt", mimeType: "text/plain")
        #expect(throws: FeedbackSubmissionError.unsupportedAttachmentType) {
            try FeedbackClient.validate([invalid])
        }
    }

    @Test func rejectsOversizedAndUnsupportedAttachments() throws {
        let oversized = FeedbackAttachment(data: Data(repeating: 1, count: FeedbackClient.maxAttachmentBytes + 1),
                                           fileName: "large.jpg", mimeType: "image/jpeg")
        #expect(throws: FeedbackSubmissionError.attachmentTooLarge) {
            try FeedbackClient().makeRequest(email: "you@example.com", message: "See this", attachments: [oversized])
        }
        let unsupported = FeedbackAttachment(data: Data([1]), fileName: "notes.txt", mimeType: "text/plain")
        #expect(throws: FeedbackSubmissionError.unsupportedAttachmentType) {
            try FeedbackClient().makeRequest(email: "you@example.com", message: "See this", attachments: [unsupported])
        }
    }

    @Test func reportsUploadProgress() async throws {
        let response = try #require(HTTPURLResponse(url: FeedbackClient.defaultEndpoint, statusCode: 200,
                                                    httpVersion: nil, headerFields: nil))
        let attachment = FeedbackAttachment(data: Data([1, 2, 3]), fileName: "screen.png", mimeType: "image/png")
        let client = FeedbackClient(uploadTransport: { _, _, progress in
            progress(0.4)
            progress(1)
            return (Data(#"{"ok":true}"#.utf8), response)
        })
        let values = ProgressBox()
        try await client.submit(email: "you@example.com", message: "Hello", attachments: [attachment]) {
            values.append($0)
        }
        #expect(values.values == [0.4, 1])
    }

    @Test func acceptsOnlySuccessfulJsonResponses() async throws {
        let response = try #require(HTTPURLResponse(url: FeedbackClient.defaultEndpoint, statusCode: 200,
                                                    httpVersion: nil, headerFields: nil))
        let client = FeedbackClient(transport: { _ in
            (Data(#"{"ok":true}"#.utf8), response)
        })
        try await client.submit(email: "you@example.com", message: "Hello", metadata: metadata)
    }

    @Test func acceptsOnlyAnExplicitMacAppVersion() {
        #expect(FeedbackAppMetadata.macAppVersion(fromHostReply: ["version": "0.8.1", "hostd": "0.4.2"]) == nil)
        #expect(FeedbackAppMetadata.macAppVersion(fromHostReply: ["app_version": "1.2.0"]) == "1.2.0")
        #expect(FeedbackAppMetadata.macAppVersion(fromHostReply: ["app_version": "/Users/test"]) == nil)
    }

    @Test func requiresAnAffirmativeReceipt() async throws {
        let response = try #require(HTTPURLResponse(url: FeedbackClient.defaultEndpoint, statusCode: 200,
                                                    httpVersion: nil, headerFields: nil))
        for payload in [#"{"ok":false}"#, #"{"ok":1}"#, #"{"ok":"true"}"#, #"{"ok":null}"#, "{}", ""] {
            let client = FeedbackClient(transport: { _ in (Data(payload.utf8), response) })
            await #expect(throws: FeedbackSubmissionError.invalidResponse) {
                try await client.submit(email: "you@example.com", message: "Hello", metadata: metadata)
            }
        }
    }

    @Test func matchesServerLimits() throws {
        let client = FeedbackClient()
        let full = String(repeating: "🙂", count: 6_000)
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

private final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Double] = []
    var values: [Double] { lock.withLock { storage } }
    func append(_ value: Double) { lock.withLock { storage.append(value) } }
}
