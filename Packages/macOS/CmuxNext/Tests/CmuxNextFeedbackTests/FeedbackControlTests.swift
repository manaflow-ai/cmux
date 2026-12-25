import CmuxNextSettings
import Foundation
import Testing
@testable import CmuxNextFeedback

/// `feedback.submit` (`cmux feedback --email --body --image`) posts what the composer's Send posts, and
/// refuses what Send refuses with the composer's own words, as cmux Classic's did.
@Suite struct FeedbackControlTests {
    let metadata = FeedbackAppMetadata(appVersion: "1.2.3")

    func control(_ log: FeedbackRequestLog, status: Int = 200) -> FeedbackControl {
        FeedbackControl(client: FeedbackClient(environment: [:], transport: recordingTransport(log, status: status)),
                        metadata: { FeedbackAppMetadata(appVersion: "1.2.3") })
    }

    @Test func itIsServedAsFeedbackSubmit() {
        #expect(FeedbackControl.methodName == "feedback.submit")
        #expect(FeedbackControl.deadline == .seconds(70))
    }

    @Test func aSubmitPostsTheReportWithItsImagesAndCountsThem() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = try writePNG(named: "shot.png", in: folder, width: 8, height: 8)
        let log = FeedbackRequestLog()
        let answer = try await control(log).submit(email: " you@example.com ", body: "The sidebar flickers.",
                                                   imagePaths: [image.path], metadata: metadata)
        #expect(answer == ["submitted": true, "attachment_count": 1])
        let request = try #require(await log.requests.first)
        let body = try #require(request.httpBody).lossyText
        #expect(multipartField("email", in: body) == "you@example.com")
        #expect(multipartField("message", in: body) == "The sidebar flickers.")
        #expect(body.contains(#"name="attachments"; filename="shot."#))
    }

    @Test func aDraftSendWouldRefuseIsInvalidParamsAndPostsNothing() async {
        let log = FeedbackRequestLog()
        let cases: [(email: String, body: String, paths: [String], message: String)] = [
            ("nope", "Hi", [], "Enter a valid email address."),
            ("you@example.com", "  ", [], "Enter a message before sending."),
            ("you@example.com", String(repeating: "a", count: 4_001), [], "Your message is too long."),
            ("you@example.com", "Hi", Array(repeating: "/tmp/a.png", count: 11), "You can attach up to 10 files."),
        ]
        for item in cases {
            await #expect(throws: FeedbackControlError(code: "invalid_params", message: item.message)) {
                try await control(log).submit(email: item.email, body: item.body, imagePaths: item.paths, metadata: metadata)
            }
        }
        #expect(await log.requests.isEmpty)
    }

    @Test func aPathThatIsNotAnImageNamesItself() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = FeedbackRequestLog()
        await #expect(throws: FeedbackControlError(code: "invalid_params", message: "One of the selected files could not be attached.",
                                           data: ["path": .string(folder.path)])) {
            try await control(log).submit(email: "you@example.com", body: "Hi", imagePaths: [folder.path], metadata: metadata)
        }
        #expect(await log.requests.isEmpty)
    }

    @Test func aRefusedPostIsRequestFailedWithTheComposersWords() async {
        await #expect(throws: FeedbackControlError(code: "request_failed", message: "Too many feedback attempts. Please try again later.")) {
            try await control(FeedbackRequestLog(), status: 429).submit(email: "you@example.com", body: "Hi",
                                                                         imagePaths: [], metadata: metadata)
        }
    }
}
