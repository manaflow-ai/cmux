import AppKit
import Foundation
import Testing
@testable import CmuxNextFeedback

/// The composer behaves as cmux Classic's did: the email is remembered, Send waits for a valid draft, images
/// attach once each up to 10, a send shows the thanks, and a failure says why and keeps the draft.
@MainActor @Suite struct SendFeedbackViewTests {
    let defaults: UserDefaults
    let suite = "cmux-feedback-tests-\(UUID().uuidString)"

    init() throws {
        defaults = try #require(UserDefaults(suiteName: suite))
    }

    func makeView(status: Int = 200, log: FeedbackRequestLog = FeedbackRequestLog(),
                  transport: FeedbackClient.Transport? = nil) -> SendFeedbackView {
        SendFeedbackView(client: FeedbackClient(environment: [:], transport: transport ?? recordingTransport(log, status: status)),
                         defaults: defaults, metadata: { FeedbackAppMetadata(appVersion: "1.0") }, chooseImages: { _ in })
    }

    @Test func sendWaitsForAValidDraftAndTheCountFollowsTheMessage() {
        defer { defaults.removePersistentDomain(forName: suite) }
        let view = makeView()
        #expect(!view.sendButton.isEnabled)
        view.setEmail("you@example.com")
        #expect(!view.sendButton.isEnabled)
        view.setMessage("Hello")
        #expect(view.sendButton.isEnabled)
        #expect(view.counterLabel.stringValue == "5/4000")
        view.setMessage(String(repeating: "a", count: 4_001))
        #expect(!view.sendButton.isEnabled)
    }

    @Test func aSendShowsTheThanksAndRemembersTheEmail() async throws {
        defer { defaults.removePersistentDomain(forName: suite) }
        let log = FeedbackRequestLog()
        let view = makeView(log: log)
        view.setEmail("  you@example.com ")
        view.setMessage("The sidebar flickers.")
        view.submit()
        #expect(view.isSubmitting)
        #expect(!view.sendButton.isEnabled)
        await view.sending?.value
        #expect(view.didSend)
        #expect(view.form.isHidden)
        #expect(!view.success.isHidden)
        #expect(await log.requests.count == 1)
        #expect(defaults.string(forKey: FeedbackSettings().storedEmailKey) == "you@example.com")
        // The next composer starts with that email.
        #expect(makeView().draft.email == "you@example.com")
    }

    @Test func aFailureSaysWhyAndKeepsTheDraft() async {
        defer { defaults.removePersistentDomain(forName: suite) }
        let view = makeView(status: 429)
        view.setEmail("you@example.com")
        view.setMessage("Hi")
        view.submit()
        await view.sending?.value
        #expect(!view.didSend)
        #expect(view.problemText == "Too many feedback attempts. Please try again later.")
        #expect(!view.problemLabel.isHidden)
        #expect(view.draft.message == "Hi")
        #expect(view.sendButton.isEnabled)
    }

    /// Send with a bad email posts nothing and says so (Return in the email field takes this path).
    @Test func anInvalidDraftPostsNothing() async {
        defer { defaults.removePersistentDomain(forName: suite) }
        let log = FeedbackRequestLog()
        let view = makeView(log: log)
        view.setEmail("nope")
        view.setMessage("Hi")
        view.submit()
        #expect(view.sending == nil)
        #expect(view.problemText == "Enter a valid email address.")
        #expect(await log.requests.isEmpty)
    }

    @Test func imagesAttachOnceEachUpToTen() async throws {
        defer { defaults.removePersistentDomain(forName: suite) }
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let urls = try (0..<11).map { try writePNG(named: "\($0).png", in: folder, width: 4, height: 4) }
        let view = makeView()
        view.addImages([urls[0], urls[0], urls[1]])
        await view.adding?.value
        #expect(view.draft.attachments.map(\.fileName) == ["0.png", "1.png"])
        #expect(view.attachmentList.arrangedSubviews.count == 2)
        #expect(view.problemText == nil)
        view.addImages(urls)
        await view.adding?.value
        #expect(view.draft.attachments.count == 10)
        #expect(view.problemText == "You can attach up to 10 images.")
        let first = try #require(view.draft.attachments.first)
        view.removeAttachment(id: first.id)
        #expect(view.draft.attachments.count == 9)
        #expect(view.attachmentList.arrangedSubviews.count == 9)
        #expect(view.problemText == nil)
    }

    @Test func aFolderIsNotAnImage() async throws {
        defer { defaults.removePersistentDomain(forName: suite) }
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let view = makeView()
        view.addImages([folder])
        await view.adding?.value
        #expect(view.draft.attachments.isEmpty)
        #expect(view.problemText == "One of the selected files could not be attached.")
    }
}
