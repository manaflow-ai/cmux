import XCTest

/// A tool call's output on the phone, as the Mac's opened tool row shows it (webviews
/// conversation/ToolRow.tsx `ToolImages`, direct/toolItems.ts): the images a call returned (closed:
/// one at the row's edge; open: a strip; a tap: full screen), Codex's `rawOutput.formatted_output`
/// and pi's `_meta.terminal_output`. Before, each of these rows said "No output.". Each state of the
/// DEBUG agent chat gallery (`AgentChatGalleryFixtures`) in its own launch, light and dark, at the
/// default text size and the largest accessibility size; screens named
/// `toolparity__<scenario>__<size>__<appearance>`.
final class AgentToolOutputParityUITests: XCTestCase {
    static let scenarios = [
        "tool-image-output", "tool-image-closed", "tool-image-read", "tool-images-several",
        "command-codex-formatted", "command-pi-terminal", "command-no-output",
    ]
    static let sizes: [String: String?] = ["default": nil, "ax5": "UICTContentSizeCategoryAccessibilityXXXL"]

    override func setUp() {
        continueAfterFailure = true
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    @MainActor
    func testToolOutputStates() {
        for size in ["default", "ax5"] {
            for look in ["light", "dark"] {
                XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
                for id in Self.scenarios { capture(id, size: size, look: look) }
            }
        }
    }

    @MainActor
    private func capture(_ id: String, size: String, look: String) {
        let app = XCUIApplication()
        app.launchArguments = ["-cmux-mobile-agent-chat-gallery", id, "-cmux-mobile-gallery-appearance", look]
        if let category = Self.sizes[size] ?? nil {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", category]
        }
        app.launchArguments += ZeroArm.arguments
        app.launch()
        let ready = app.descendants(matching: .any)["chatGallery.ready.\(id)"]
        guard ready.waitForExistence(timeout: 30) else {
            XCTFail("\(id) (\(size), \(look)) never became ready")
            return
        }
        // The thumbnails decode off the main thread.
        Thread.sleep(forTimeInterval: 1.2)
        shot(app, "toolparity__\(id)__\(size)__\(look)")
        let images = app.descendants(matching: .any).matching(identifier: "tool.image")
        if id.hasPrefix("tool-image"), id != "tool-image-closed" {
            XCTAssertGreaterThan(images.count, 0, "\(id): the opened row shows the images the tool returned")
        }
        // A tap opens the image full screen (the same preview as a sent photo).
        if id == "tool-image-read" || id == "tool-images-several", size == "default" {
            let first = images.firstMatch
            if first.waitForExistence(timeout: 3), first.isHittable {
                first.tap()
                Thread.sleep(forTimeInterval: 1.6)
                shot(app, "toolparity__\(id)-fullscreen__\(size)__\(look)")
            } else {
                XCTFail("\(id): the image is not on screen to tap")
            }
        }
        if id == "command-codex-formatted" {
            XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "No such file or directory")).firstMatch.exists
                || app.descendants(matching: .any).containing(NSPredicate(format: "label CONTAINS %@", "No such file or directory")).firstMatch.exists,
                "Codex's formatted_output shows as the command's output")
        }
        app.terminate()
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
