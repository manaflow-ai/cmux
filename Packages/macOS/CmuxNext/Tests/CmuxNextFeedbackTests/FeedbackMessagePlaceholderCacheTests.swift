import AppKit
@testable import CmuxNextFeedback
import Testing

/// Verifies ``FeedbackMessageTextView`` renders its cached placeholder cleanly and recognizes
/// supported video extensions via its static extension set.
@MainActor @Suite struct FeedbackMessagePlaceholderCacheTests {
    @Test func rendersPlaceholderAcrossRedrawsAndChecksVideoExtensions() throws {
        let view = FeedbackMessageTextView(frame: NSRect(x: 0, y: 0, width: 280, height: 96))
        view.placeholder = "Describe what happened..."
        view.placeholderColor = .secondaryLabelColor

        let rep1 = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep1)
        let rep2 = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep2)
        #expect(rep1.cgImage != nil && rep2.cgImage != nil)

        #expect(FeedbackMessageTextView.isSupportedMediaURL(URL(fileURLWithPath: "/tmp/clip.mp4")))
        #expect(FeedbackMessageTextView.isSupportedMediaURL(URL(fileURLWithPath: "/tmp/clip.MOV")))
        #expect(!FeedbackMessageTextView.isSupportedMediaURL(URL(fileURLWithPath: "/tmp/notes.txt")))
    }
}
