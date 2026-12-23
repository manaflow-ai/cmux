import XCTest

/// A controlled transport exercises the UI without sending a report to support.
final class SettingsFeedbackComposerUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor func testLightDraftAndSending() { walk(appearance: "light", outcome: "sending") }
    @MainActor func testDarkDraftAndSending() { walk(appearance: "dark", outcome: "sending") }
    @MainActor func testLightSent() { walk(appearance: "light", outcome: "success") }
    @MainActor func testDarkSent() { walk(appearance: "dark", outcome: "success") }
    @MainActor func testLightError() { walk(appearance: "light", outcome: "error") }
    @MainActor func testDarkError() { walk(appearance: "dark", outcome: "error") }
    @MainActor func testLightAttachmentPreviewAndProgress() { walkAttachments(appearance: "light") }
    @MainActor func testDarkAttachmentPreviewAndProgress() { walkAttachments(appearance: "dark") }
    @MainActor func testLightAttachmentLimit() { walkAttachmentLimit(appearance: "light") }
    @MainActor func testDarkAttachmentLimit() { walkAttachmentLimit(appearance: "dark") }
    @MainActor func testLightCombinedLimit() { walkAttachmentLimit(appearance: "light", combined: true) }
    @MainActor func testDarkCombinedLimit() { walkAttachmentLimit(appearance: "dark", combined: true) }
    @MainActor func testLightAttachmentMenu() { walkAttachmentMenu(appearance: "light") }
    @MainActor func testDarkAttachmentMenu() { walkAttachmentMenu(appearance: "dark") }
    @MainActor func testLightPhotosPickerOpens() { walkPhotosPicker(appearance: "light") }
    @MainActor func testDarkPhotosPickerOpens() { walkPhotosPicker(appearance: "dark") }
    @MainActor func testLightMessageLimit() { walkMessageLimit(appearance: "light") }
    @MainActor func testDarkMessageLimit() { walkMessageLimit(appearance: "dark") }

    @MainActor private func launch(_ appearance: String, outcome: String, selection: String? = nil) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_FEEDBACK_DEMO"] = outcome
        app.launchEnvironment["CMUX_MOBILE_FEEDBACK_DEMO_ATTACH"] = selection
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "settings",
                                "-cmuxMobile.settings.appearance", appearance]
        app.launch()
        app.passFirstRunSetup(appearTimeout: 1)
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 30))
        let field = app.textViews["settings.feedback.field"].firstMatch
        let send = app.buttons["settings.feedback.send"].firstMatch
        let metadata = app.buttons["settings.feedback.metadata"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(field.frame.minY < app.windows.firstMatch.frame.height * 0.72,
                      "Feedback row should remain near the top of Settings.\n\(app.debugDescription)")
        XCTAssertTrue(field.isHittable && send.isHittable && metadata.isHittable, app.debugDescription)
        return app
    }

    @MainActor
    private func walk(appearance: String, outcome: String) {
        let app = launch(appearance, outcome: outcome)
        defer { app.terminate() }
        let field = app.textViews["settings.feedback.field"].firstMatch
        let send = app.buttons["settings.feedback.send"].firstMatch
        let status = app.staticTexts["settings.feedback.status"].firstMatch
        let attachments = app.buttons["settings.feedback.attach"].firstMatch
        XCTAssertTrue(attachments.exists, "Feedback should offer one attachment menu button.")
        XCTAssertFalse(send.isEnabled)
        if outcome == "sending" { shot(app, "feedback-\(appearance)-empty") }
        // Cover both the text itself and the padding above the first line.
        let keyboard = app.keyboards.firstMatch
        if outcome == "sending" {
            field.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0))
                .withOffset(CGVector(dx: 0, dy: -4)).tap()
        } else {
            field.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        XCTAssertTrue(keyboard.waitForExistence(timeout: 8))
        let first = "I use cmux on my commute."
        field.typeText(first)
        XCTAssertTrue(send.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        if outcome == "sending" {
            shot(app, "feedback-\(appearance)-typing")
            let height = field.frame.height
            field.typeText("\nCould I pin a workspace?\nThat would save a few taps.")
            XCTAssertGreaterThan(field.frame.height, height)
            shot(app, "feedback-\(appearance)-multiline")
        }
        XCTAssertTrue(send.isHittable, "The keyboard must leave the arrow in reach.")
        XCTAssertLessThanOrEqual(send.frame.maxY, keyboard.frame.minY)
        send.tap()
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))
        switch outcome {
        case "success":
            XCTAssertTrue(status.wait(for: \.label, toEqual: "Feedback sent. Thanks for helping improve cmux.", timeout: 10))
            XCTAssertFalse(send.isEnabled)
            XCTAssertFalse((field.value as? String ?? "").contains(first))
            shot(app, "feedback-\(appearance)-sent")
        case "error":
            XCTAssertTrue(status.wait(for: \.label, toEqual: "Couldn’t send feedback. Check your connection and try again.", timeout: 10))
            XCTAssertEqual(field.value as? String, first)
            XCTAssertTrue(send.isEnabled)
            shot(app, "feedback-\(appearance)-error")
        default:
            XCTAssertTrue(status.wait(for: \.label, toEqual: "Sending…", timeout: 10))
            XCTAssertFalse(send.isEnabled)
            shot(app, "feedback-\(appearance)-sending")
        }
    }

    @MainActor
    private func walkAttachments(appearance: String) {
        let app = launch(appearance, outcome: "sending", selection: "1")
        defer { app.terminate() }
        let field = app.textViews["settings.feedback.field"].firstMatch
        let count = app.staticTexts["settings.feedback.attachmentCount"].firstMatch
        let remove = app.buttons["settings.feedback.remove.Photo.png"].firstMatch
        XCTAssertTrue(count.wait(for: \.label, toEqual: "3/10", timeout: 5))
        XCTAssertTrue(remove.isHittable, app.debugDescription)
        shot(app, "feedback-\(appearance)-attachments")
        remove.tap()
        XCTAssertTrue(count.wait(for: \.label, toEqual: "2/10", timeout: 5))
        shot(app, "feedback-\(appearance)-removed")

        let metadata = app.buttons["settings.feedback.metadata"].firstMatch
        metadata.tap()
        let last = app.staticTexts["Recent error codes"].firstMatch
        if !last.wait(for: \.isHittable, toEqual: true, timeout: 2) { app.swipeUp(velocity: 650) }
        XCTAssertTrue(last.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(app.staticTexts["Paired Mac app version"].exists)
        shot(app, "feedback-\(appearance)-metadata")
        metadata.tap()
        if !field.isHittable { app.swipeDown(velocity: 650) }
        field.tap()
        field.typeText("Attachment repro")
        let send = app.buttons["settings.feedback.send"].firstMatch
        XCTAssertTrue(send.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        XCTAssertLessThanOrEqual(send.frame.maxY, app.keyboards.firstMatch.frame.minY)
        send.tap()
        XCTAssertTrue(app.staticTexts["settings.feedback.status"].wait(for: \.label, toEqual: "Uploading attachments…", timeout: 8))
        XCTAssertFalse(send.isEnabled)
        XCTAssertFalse(app.buttons["settings.feedback.remove.Clip.mov"].firstMatch.isEnabled)
        shot(app, "feedback-\(appearance)-attachment-sending")
    }

    @MainActor private func walkAttachmentLimit(appearance: String, combined: Bool = false) {
        let app = launch(appearance, outcome: "success", selection: combined ? "combined" : "limit")
        defer { app.terminate() }
        let status = app.staticTexts["settings.feedback.status"].firstMatch
        let send = app.buttons["settings.feedback.send"].firstMatch
        let field = app.textViews["settings.feedback.field"].firstMatch
        let warning = combined ? "Attachments must total 4 MB or less." : "Each attachment must be 4 MB or smaller."
        XCTAssertEqual(status.label, warning)
        XCTAssertFalse(app.buttons["settings.feedback.dismiss"].exists)
        XCTAssertTrue(send.isEnabled)
        shot(app, "feedback-\(appearance)-" + (combined ? "combined" : "attachment-limit"))
        if combined {
            XCTAssertEqual(field.value as? String, "Could I pin a workspace?")
            send.tap()
            XCTAssertTrue(status.wait(for: \.label, toEqual: "Feedback sent. Thanks for helping improve cmux.", timeout: 10))
        } else {
            field.tap()
            field.typeText(" More details.")
            XCTAssertTrue(status.wait(for: \.label, toEqual: "Your feedback is sent to cmux with this app’s version.", timeout: 5))
            XCTAssertTrue(send.isEnabled)
        }
    }

    @MainActor private func walkMessageLimit(appearance: String) {
        let app = launch(appearance, outcome: "error", selection: "long")
        defer { app.terminate() }
        XCTAssertFalse(app.buttons["settings.feedback.send"].firstMatch.isEnabled)
        XCTAssertEqual(app.staticTexts["settings.feedback.status"].firstMatch.label, "Shorten your feedback to 12,000 characters or fewer.")
        shot(app, "feedback-\(appearance)-limit")
    }

    @MainActor private func walkAttachmentMenu(appearance: String) {
        let app = launch(appearance, outcome: "sending")
        defer { app.terminate() }
        let attach = app.buttons["settings.feedback.attach"].firstMatch
        XCTAssertTrue(attach.isHittable, app.debugDescription)
        attach.tap()
        let photos = app.buttons["settings.feedback.photos"].firstMatch
        let files = app.buttons["settings.feedback.files"].firstMatch
        XCTAssertTrue(photos.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(files.exists, app.debugDescription)
        shot(app, "feedback-\(appearance)-attachment-menu")
    }

    @MainActor
    private func walkPhotosPicker(appearance: String) {
        let app = launch(appearance, outcome: "sending")
        defer { app.terminate() }
        let attach = app.buttons["settings.feedback.attach"].firstMatch
        XCTAssertTrue(attach.isHittable, app.debugDescription)
        attach.tap()
        let photos = app.buttons["settings.feedback.photos"].firstMatch
        XCTAssertTrue(photos.waitForExistence(timeout: 5), app.debugDescription)
        photos.tap()
        let pickerChrome = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == 'Collections' OR label BEGINSWITH 'Select up to'"))
            .firstMatch
        XCTAssertTrue(pickerChrome.waitForExistence(timeout: 12),
                      "Photos picker did not open and the app may have crashed.\n\(app.debugDescription)")
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

/// Focused regression coverage for the system Photos sheet. Keeping this separate from the
/// state gallery suite lets fleet jobs diagnose a presentation crash without replaying every
/// composer state.
final class SettingsFeedbackPhotosPickerCrashUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor func testLightPhotosPickerOpens() { verify(appearance: "light") }
    @MainActor func testDarkPhotosPickerOpens() { verify(appearance: "dark") }

    @MainActor
    private func verify(appearance: String) {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_FEEDBACK_DEMO"] = "sending"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "settings",
                                "-cmuxMobile.settings.appearance", appearance]
        app.launch()
        app.passFirstRunSetup(appearTimeout: 1)
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 30))
        let attach = app.buttons["settings.feedback.attach"].firstMatch
        XCTAssertTrue(attach.waitForExistence(timeout: 8), app.debugDescription)
        let composerShot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        composerShot.name = "feedback-composer-\(appearance)-before-photos-picker"
        composerShot.lifetime = .keepAlways
        add(composerShot)
        attach.tap()
        let photos = app.buttons["settings.feedback.photos"].firstMatch
        XCTAssertTrue(photos.waitForExistence(timeout: 5), app.debugDescription)
        photos.tap()
        let pickerChrome = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == 'Collections' OR label BEGINSWITH 'Select up to'"))
            .firstMatch
        XCTAssertTrue(pickerChrome.waitForExistence(timeout: 12),
                      "Photos picker did not open and the app may have crashed.\n\(app.debugDescription)")
        let pickerShot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        pickerShot.name = "feedback-photos-picker-\(appearance)-opened"
        pickerShot.lifetime = .keepAlways
        add(pickerShot)
        app.terminate()
    }
}
