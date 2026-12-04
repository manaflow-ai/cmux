import XCTest

/// Capture only (verify refs, not a PR): the agent chat gallery states the I35 audit fixes and Aziz's
/// 2026-12-04 polish touch, light and dark, at the default size and AX5, so a before and an after run
/// on each iPhone can be laid side by side. Names: `audit__<id>__<size>__<look>`. The slash list at
/// AX5 is left out: it hangs the base on a small phone, and its proof is its own video.
final class AgentChatAuditMatrixUITests: XCTestCase {
    static let ids = [
        "composer-slash", "composer-draft", "composer-plan-mode", "queued", "queue-paused", "failed-codex", "edit-failed",
        "read-file", "command-succeeded", "tool-group", "thought-collapsed", "who-else", "incoming-agent", "answer-code",
    ]
    static let ax5 = "UICTContentSizeCategoryAccessibilityXXXL"

    override func setUp() {
        continueAfterFailure = true
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    @MainActor
    func testMatrix() {
        for size in ["default", "ax5"] {
            for look in ["light", "dark"] {
                XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
                for id in Self.ids where !(id == "composer-slash" && size == "ax5") { capture(id, size: size, look: look) }
            }
        }
    }

    @MainActor
    private func capture(_ id: String, size: String, look: String) {
        let app = XCUIApplication()
        app.launchArguments = ["-cmux-mobile-agent-chat-gallery", id, "-cmux-mobile-gallery-appearance", look]
        if size == "ax5" { app.launchArguments += ["-UIPreferredContentSizeCategoryName", Self.ax5] }
        app.launch()
        let name = "audit__\(id)__\(size)__\(look)"
        if !app.descendants(matching: .any)["chatGallery.ready.\(id)"].waitForExistence(timeout: 30) {
            XCTFail("\(name) never became ready")
        }
        if id == "composer-slash" {
            _ = app.keyboards.firstMatch.waitForExistence(timeout: 6)
            dismissKeyboardIntro(app)
        }
        Thread.sleep(forTimeInterval: 1.0)
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        app.terminate()
    }

    /// A new simulator's first keyboard shows the system's slide-to-type introduction over the app.
    @MainActor
    private func dismissKeyboardIntro(_ app: XCUIApplication) {
        for owner in [app, XCUIApplication(bundleIdentifier: "com.apple.springboard")] {
            let button = owner.buttons["Continue"].firstMatch
            if button.waitForExistence(timeout: 1.5), button.isHittable {
                button.tap()
                Thread.sleep(forTimeInterval: 0.8)
                return
            }
        }
    }
}
