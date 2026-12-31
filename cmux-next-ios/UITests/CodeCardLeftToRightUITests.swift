import XCTest

/// A command's output and a code block read left to right in every language. On an Arabic phone
/// the output card laid its lines out right to left: each line was right-aligned and a line wider
/// than the card lost its start ("0.1.0 (cmux-next-ios/…" for "Compiling cmux-mobile-link v0.1.0").
/// This opens the DEBUG agent chat gallery's `command-succeeded-open` state (a finished
/// `cargo test` with its output open) in Arabic and checks the output's text starts at the card's
/// left edge, not off it.
final class CodeCardLeftToRightUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testCommandOutputStartsAtTheLeftInArabic() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-cmux-mobile-agent-chat-gallery", "command-succeeded-open",
            "-AppleLanguages", "(ar)", "-AppleLocale", "ar_SA",
        ]
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.descendants(matching: .any)["chatGallery.ready.command-succeeded-open"].waitForExistence(timeout: 30),
                      "the gallery's command-succeeded-open state never became ready")
        let output = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "$ cargo test")).firstMatch
        XCTAssertTrue(output.waitForExistence(timeout: 15), "no open command output\n\(app.debugDescription)")
        Thread.sleep(forTimeInterval: 1.0)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "code-card-ltr-ar"
        attachment.lifetime = .keepAlways
        add(attachment)
        let window = app.windows.firstMatch.frame
        // The card sits inside the chat's side margin, its text 16 pt in: the text starts there.
        XCTAssertGreaterThanOrEqual(output.frame.minX, window.minX + 24,
                                    "the output's lines start off the card's left edge (right-to-left layout): \(output.frame)")
        XCTAssertLessThan(output.frame.minX, window.midX, "the output is not left-aligned: \(output.frame)")
    }
}
