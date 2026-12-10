import Foundation
import Testing
@testable import CmuxNextFeedback

/// The request matches what cmux Classic posts and what `web/app/api/feedback/route.ts` reads.
@Suite struct FeedbackClientTests {
    let metadata = FeedbackAppMetadata(appVersion: "1.2.3", appBuild: "456", appCommit: "abc123",
                                       bundleIdentifier: "com.cmuxterm.app.next", osVersion: "Version 26.1",
                                       localeIdentifier: "en-US", hardwareModel: "Mac15,3", chip: "Apple M3 Max",
                                       memoryGB: "64 GB", architecture: "arm64", displayInfo: "1 display, 1512x982 @2x")

    @Test func postsTheRoutesFieldsWithTrimmedText() async throws {
        let log = FeedbackRequestLog()
        let client = FeedbackClient(environment: [:], transport: recordingTransport(log))
        let draft = FeedbackDraft(email: "  you@example.com ", message: "\n  The sidebar flickers.  \n")
        try await client.submit(draft, metadata: metadata)

        let request = try #require(await log.requests.first)
        #expect(request.url?.absoluteString == "https://cmux.com/api/feedback")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
        let contentType = try #require(request.value(forHTTPHeaderField: "Content-Type"))
        #expect(contentType.hasPrefix("multipart/form-data; boundary=Boundary-"))
        let body = try #require(request.httpBody).lossyText
        #expect(multipartField("email", in: body) == "you@example.com")
        #expect(multipartField("message", in: body) == "The sidebar flickers.")
        // NEXT stamps its build type so the route's subject reads "[next v1.2.3]".
        #expect(multipartField("buildType", in: body) == "next")
        #expect(multipartField("appVersion", in: body) == "1.2.3")
        #expect(multipartField("appCommit", in: body) == "abc123")
        #expect(multipartField("locale", in: body) == "en-US")
        #expect(multipartField("displayInfo", in: body) == "1 display, 1512x982 @2x")
        #expect(body.hasSuffix("--\r\n"))
    }

    @Test func statusAndTransportFailuresAreTyped() async {
        let log = FeedbackRequestLog()
        let draft = FeedbackDraft(email: "you@example.com", message: "Hi")
        await #expect(throws: FeedbackSubmissionError.rejected(statusCode: 429)) {
            try await FeedbackClient(environment: [:], transport: recordingTransport(log, status: 429)).submit(draft, metadata: metadata)
        }
        await #expect(throws: FeedbackSubmissionError.transport(.notConnectedToInternet)) {
            try await FeedbackClient(environment: [:], transport: { _ in throw URLError(.notConnectedToInternet) })
                .submit(draft, metadata: metadata)
        }
        await #expect(throws: FeedbackSubmissionError.invalidEndpoint) {
            try await FeedbackClient(settings: FeedbackSettings(defaultEndpoint: ""), environment: [:], transport: recordingTransport(log))
                .submit(draft, metadata: metadata)
        }
    }

    /// A small PNG goes as it is, under its own name and type.
    @Test func aSmallImageGoesAsItIs() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try writePNG(named: "shot.png", in: folder, width: 32, height: 32)
        let attachment = try FeedbackAttachment(url: url)
        #expect(attachment.mimeType == "image/png")
        let request = try await FeedbackClient(environment: [:]).makeRequest(
            FeedbackDraft(email: "you@example.com", message: "Hi", attachments: [attachment]), metadata: metadata)
        let body = try #require(request.httpBody)
        let png = try Data(contentsOf: url)
        #expect(body.range(of: png) != nil)
        #expect(body.lossyText.contains("name=\"attachments\"; filename=\"shot.png\"\r\nContent-Type: image/png"))
    }

    /// A small video under budget goes as it is, preserving its video MIME type.
    @Test func aSmallVideoGoesAsItIs() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("repro.mp4")
        let bytes = Data(repeating: 0x2A, count: 1_024)
        try bytes.write(to: url)
        let attachment = try FeedbackAttachment(url: url)
        #expect(attachment.isVideo)
        #expect(attachment.mimeType == "video/mp4")
        let request = try await FeedbackClient(environment: [:]).makeRequest(
            FeedbackDraft(email: "you@example.com", message: "Video repro", attachments: [attachment]), metadata: metadata)
        let body = try #require(request.httpBody)
        #expect(body.range(of: bytes) != nil)
        #expect(body.lossyText.contains("name=\"attachments\"; filename=\"repro.mp4\"\r\nContent-Type: video/mp4"))
    }

    /// Images over the budget are downsampled to JPEGs that fit it together, in the order they were picked.
    @Test func largeImagesAreDownsampledToFitTheBudget() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = try FeedbackAttachment(url: writePNG(named: "first.png", in: folder, width: 1_200, height: 900))
        let second = try FeedbackAttachment(url: writePNG(named: "second.png", in: folder, width: 1_000, height: 800))
        let budget = 600_000
        #expect(first.fileSize + second.fileSize > Int64(budget))
        let prepared = try await FeedbackImagePreparer(budget: budget).prepare([first, second])
        #expect(prepared.map(\.fileName) == ["first.jpg", "second.jpg"])
        #expect(prepared.allSatisfy { $0.mimeType == "image/jpeg" })
        #expect(prepared.reduce(0) { $0 + $1.data.count } <= budget)
    }

    @Test func fileNamesCannotBreakOutOfTheirHeader() {
        #expect(FeedbackMultipart.fileName("a\"b\r\nContent-Type: text/html.png") == "abContent-Type: text/html.png")
        #expect(FeedbackImagePreparer.jpegName("shot.png") == "shot.jpg")
        #expect(FeedbackImagePreparer.jpegName("") == "feedback-image.jpg")
        #expect(FeedbackImagePreparer.mp4Name("clip.mov") == "clip.mp4")
        #expect(FeedbackImagePreparer.mp4Name("") == "feedback-video.mp4")
    }

    @Test func displaysReadAsClassicWritesThem() {
        #expect(FeedbackAppMetadata.displayDescription([(CGSize(width: 1_512, height: 982), 2)]) == "1 display, 1512x982 @2x")
        #expect(FeedbackAppMetadata.displayDescription([(CGSize(width: 1_512, height: 982), 2), (CGSize(width: 2_560, height: 1_440), 1)])
            == "2 displays, 1512x982 @2x; 2560x1440 @1x")
    }
}
