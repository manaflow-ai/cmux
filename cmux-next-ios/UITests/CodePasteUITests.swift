import UIKit
import XCTest

/// Aziz, 2026-12-05: "we should enable pasting in the email code in login for ios". The emailed
/// sign-in code (`FWT88N`) could not be pasted: the boxes drew over a 1 x 1 hidden field, so a
/// hold on them showed no Paste, and there was no Paste button.
///
/// The test runner fills the pasteboard, as Mail would. Each test then pastes the way a person
/// does and reads the field's value (the code the boxes show):
/// - a hold on the boxes shows the system edit menu, and its Paste fills them;
/// - the Paste button under the empty boxes fills them;
/// - the Mac pairing layout (4 + 4 boxes, `-cmux-mobile-code-boxes pairing`) takes "ABCD-EFGH";
/// - at the largest accessibility text size the button still shows and pastes.
/// No paste asks "Allow Paste" (the edit menu's Paste and the system Paste button are the
/// person's own), and nothing reads the pasteboard when the step opens. The email step runs
/// on the mock account, opened on its code step by `-cmux-mobile-email`; its check takes 10 s
/// (`CMUX_MOBILE_MOCK_AUTH_DELAY`) so the pasted code stays on screen to be read, and the mock
/// refuses every code but 424242, so a pasted `FWT88N` verifies, fails and clears.
final class CodePasteUITests: XCTestCase {
    private static let largestText = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]

    override func setUp() {
        continueAfterFailure = false
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
        super.tearDown()
    }

    @MainActor
    func testHoldOnTheBoxesPastesTheEmailedCodeLight() throws {
        try holdPastesEmailCode(look: .light, name: "light")
    }

    @MainActor
    func testHoldOnTheBoxesPastesTheEmailedCodeDark() throws {
        try holdPastesEmailCode(look: .dark, name: "dark")
    }

    @MainActor
    func testPasteButtonPastesTheEmailedCodeLight() throws {
        try buttonPastesEmailCode(look: .light, name: "light", extra: [])
    }

    @MainActor
    func testPasteButtonPastesTheEmailedCodeDark() throws {
        try buttonPastesEmailCode(look: .dark, name: "dark", extra: [])
    }

    @MainActor
    func testPasteButtonAtTheLargestTextSize() throws {
        try buttonPastesEmailCode(look: .light, name: "ax-xxxl", extra: Self.largestText)
    }

    /// A code the message writes in groups, inside the rest of the message, pasted from a hold:
    /// it fills every box and signs in (the mock takes 424242). Light and dark.
    @MainActor
    func testHoldPastesAGroupedCodeFromAMessageLight() throws {
        try holdPastesAndSignsIn(copied: "Your cmux code: 424 242", look: .light, name: "grouped-light")
    }

    @MainActor
    func testHoldPastesAGroupedCodeFromAMessageDark() throws {
        try holdPastesAndSignsIn(copied: "Your cmux code: 424 242", look: .dark, name: "grouped-dark")
    }

    /// An Arabic-region SMS writes the code in Arabic-Indic digits: the Paste button fills
    /// the boxes with 424242 and signs in.
    @MainActor
    func testPasteButtonTakesArabicIndicDigits() throws {
        UIPasteboard.general.string = "رمز cmux: ٤٢٤٢٤٢"
        let app = launchEmailStep(look: .light, extra: [])
        let field = try codeField(app)
        let button = pasteButton(app)
        XCTAssertTrue(button.waitForExistence(timeout: 10), "the empty boxes show a Paste button\n\(app.debugDescription)")
        shoot(app, "arabic-01-empty")
        button.tap()
        XCTAssertTrue(waitForValue(field, "424242"), "Arabic-Indic digits paste as 424242; value \(String(describing: field.value))")
        shoot(app, "arabic-02-pasted")
        XCTAssertTrue(app.staticTexts["Check your email"].waitForNonExistence(timeout: 30), "the pasted code signed in\n\(app.debugDescription)")
        shoot(app, "arabic-03-signed-in")
    }

    /// Part of a code goes in and waits: no check, no error; typing the rest signs in.
    @MainActor
    func testAPartialPasteWaitsForTheRest() throws {
        UIPasteboard.general.string = "424"
        let app = launchEmailStep(look: .light, extra: [])
        let field = try codeField(app)
        try holdAndPaste(app, field, shot: "partial-01-hold-menu")
        XCTAssertTrue(waitForValue(field, "424"), "the part fills three boxes; value \(String(describing: field.value))")
        XCTAssertFalse(waitForValue(field, "", timeout: 3), "a part is not checked")
        XCTAssertTrue(app.staticTexts["Check your email"].exists)
        shoot(app, "partial-02-pasted")
        field.typeText("242")
        XCTAssertTrue(app.staticTexts["Check your email"].waitForNonExistence(timeout: 30), "typing the rest signs in\n\(app.debugDescription)")
        shoot(app, "partial-03-signed-in")
    }

    /// A copied link has no code in it: the boxes stay empty, nothing is checked, no error.
    @MainActor
    func testPastingTextWithNoCodeLeavesTheBoxes() throws {
        UIPasteboard.general.string = "https://cmux.com/auth/sign-in?code=fwt88n&state=1"
        let app = launchEmailStep(look: .dark, extra: [])
        let field = try codeField(app)
        try holdAndPaste(app, field, shot: "invalid-01-hold-menu")
        XCTAssertFalse(waitForValue(field, "FWT88N", timeout: 2))
        XCTAssertEqual(field.value as? String ?? "", "", "the boxes stay empty")
        XCTAssertFalse(app.staticTexts["That code didn't work. Try again."].exists, "nothing was checked")
        shoot(app, "invalid-02-unchanged")
    }

    /// The pairing layout: a hold pastes "ABCD-EFGH" as ABCDEFGH.
    @MainActor
    func testHoldPastesThePairingCode() throws {
        UIPasteboard.general.string = "ABCD-EFGH"
        let app = launchLab(look: .light)
        let field = try codeField(app)
        shoot(app, "pairing-01-empty")
        try holdAndPaste(app, field, shot: "pairing-02-hold-menu")
        XCTAssertTrue(waitForValue(field, "ABCDEFGH"), "the pairing boxes hold the pasted code; value \(String(describing: field.value))")
        XCTAssertEqual(app.staticTexts["codeBoxesLab.code"].label, "ABCDEFGH")
        try assertNoPastePrompt(app)
        shoot(app, "pairing-03-pasted")
        // The Paste button goes once a character is in.
        let button = pasteButton(app)
        XCTAssertFalse(button.exists && button.isHittable, "the Paste button hides once the boxes hold a code")
    }

    /// The pairing layout's Paste button, dark.
    @MainActor
    func testPasteButtonPastesThePairingCodeDark() throws {
        UIPasteboard.general.string = "Pairing code: abcd-efgh"
        let app = launchLab(look: .dark)
        let field = try codeField(app)
        let button = pasteButton(app)
        XCTAssertTrue(button.waitForExistence(timeout: 10), "the empty pairing boxes show a Paste button\n\(app.debugDescription)")
        assertDrawn(button, app)
        shoot(app, "pairing-dark-01-empty")
        button.tap()
        XCTAssertTrue(waitForValue(field, "ABCDEFGH"), "the Paste button fills the pairing boxes; value \(String(describing: field.value))")
        shoot(app, "pairing-dark-02-pasted")
        try assertNoPastePrompt(app)
    }

    // MARK: Email step

    @MainActor
    private func holdPastesEmailCode(look: XCUIDevice.Appearance, name: String) throws {
        // Copied before the step opens: nothing may read it until the person pastes.
        UIPasteboard.general.string = "Your code is fwt-88n"
        let app = launchEmailStep(look: look, extra: [])
        let field = try codeField(app)
        try assertNoPastePrompt(app)
        XCTAssertEqual(field.value as? String ?? "", "", "nothing is pasted until the person pastes")
        shoot(app, "email-\(name)-01-empty")

        try holdAndPaste(app, field, shot: "email-\(name)-02-hold-menu")
        // Read while the check runs (the mock's delay); the prompt check takes 3 s, so it goes after.
        XCTAssertTrue(waitForValue(field, "FWT88N"), "a hold, then Paste, fills the boxes with the code; value \(String(describing: field.value))")
        shoot(app, "email-\(name)-03-pasted")
        try assertNoPastePrompt(app)
        // A full code verifies at once: the mock refuses FWT88N, so the boxes clear.
        XCTAssertTrue(waitForValue(field, "", timeout: 20), "the pasted code was verified (refused by the mock and cleared)")
        XCTAssertTrue(app.keyboards.firstMatch.exists, "the keyboard stays up for the next try\n\(app.debugDescription)")
        shoot(app, "email-\(name)-04-verified-refused")
    }

    @MainActor
    private func buttonPastesEmailCode(look: XCUIDevice.Appearance, name: String, extra: [String]) throws {
        UIPasteboard.general.string = "Your code is 424242"
        let app = launchEmailStep(look: look, extra: extra)
        let field = try codeField(app)
        let button = pasteButton(app)
        XCTAssertTrue(button.waitForExistence(timeout: 10), "the empty boxes show a Paste button\n\(app.debugDescription)")
        if !button.isHittable {
            // A held drag in the margin above the keyboard, no fling: a tap while the step still
            // scrolls only stops the scroll, and a drag on the keyboard does not scroll it.
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.04, dy: 0.5))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -300)),
                        withVelocity: .slow, thenHoldForDuration: 0.3)
            _ = RowFrames.settled(app) { $0.identifier == "codeBoxes.paste" ? $0.identifier : nil }
        }
        assertDrawn(button, app)
        try assertNoPastePrompt(app)
        shoot(app, "button-\(name)-01-empty")

        button.tap()
        XCTAssertTrue(waitForValue(field, "424242"), "the Paste button fills the boxes; value \(String(describing: field.value))")
        shoot(app, "button-\(name)-02-pasted")
        try assertNoPastePrompt(app)
        // The mock's good code: the step verifies at once and signs in, closing the sheet.
        XCTAssertTrue(app.staticTexts["Check your email"].waitForNonExistence(timeout: 30), "the pasted code signed in\n\(app.debugDescription)")
        shoot(app, "button-\(name)-03-signed-in")
    }

    @MainActor
    private func holdPastesAndSignsIn(copied: String, look: XCUIDevice.Appearance, name: String) throws {
        UIPasteboard.general.string = copied
        let app = launchEmailStep(look: look, extra: [])
        let field = try codeField(app)
        shoot(app, "\(name)-01-empty")
        try holdAndPaste(app, field, shot: "\(name)-02-hold-menu")
        XCTAssertTrue(waitForValue(field, "424242"), "the grouped code fills every box; value \(String(describing: field.value))")
        shoot(app, "\(name)-03-pasted")
        try assertNoPastePrompt(app)
        XCTAssertTrue(app.staticTexts["Check your email"].waitForNonExistence(timeout: 30), "the pasted code signed in\n\(app.debugDescription)")
        shoot(app, "\(name)-04-signed-in")
    }

    // MARK: Helpers

    @MainActor
    private func launchEmailStep(look: XCUIDevice.Appearance, extra: [String]) -> XCUIApplication {
        XCUIDevice.shared.appearance = look
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_CLEAR_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH_DELAY"] = "10"
        app.launchArguments += ["-cmux-mobile-email", "someone@example.com", "-cmux-mobile-no-restore"] + extra
        app.launch()
        XCTAssertTrue(app.staticTexts["Check your email"].waitForExistence(timeout: 30), "code step\n\(app.debugDescription)")
        dismissKeyboardTip(app)
        return app
    }

    @MainActor
    private func launchLab(look: XCUIDevice.Appearance) -> XCUIApplication {
        XCUIDevice.shared.appearance = look
        let app = XCUIApplication()
        app.launchArguments += ["-cmux-mobile-code-boxes", "pairing",
                                "-cmux-mobile-gallery-appearance", look == .dark ? "dark" : "light"]
        app.launch()
        dismissKeyboardTip(app)
        return app
    }

    @MainActor
    private func codeField(_ app: XCUIApplication) throws -> XCUIElement {
        let field = app.textFields["Code"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 20), "code field\n\(app.debugDescription)")
        return field
    }

    @MainActor
    private func pasteButton(_ app: XCUIApplication) -> XCUIElement {
        let byID = app.buttons["codeBoxes.paste"]
        return byID.exists ? byID : app.buttons.matching(NSPredicate(format: "label == 'Paste'")).firstMatch
    }

    /// The paste control draws nothing, and pastes nothing, below its smallest size (41 x 34 pt).
    @MainActor
    private func assertDrawn(_ button: XCUIElement, _ app: XCUIApplication) {
        XCTAssertTrue(button.isHittable, "the Paste button can be reached\n\(app.debugDescription)")
        XCTAssertGreaterThanOrEqual(button.frame.width, 41, "the Paste button is at least its smallest width; \(button.frame)")
        XCTAssertGreaterThanOrEqual(button.frame.height, 34, "the Paste button is at least its smallest height; \(button.frame)")
    }

    /// A fresh simulator covers its first letter keyboard with the "slide to type" tip.
    @MainActor
    private func dismissKeyboardTip(_ app: XCUIApplication) {
        _ = app.keyboards.firstMatch.waitForExistence(timeout: 5)
        let tip = app.buttons["Continue"].firstMatch
        if tip.waitForExistence(timeout: 2) { tip.tap() }
    }

    /// Holds the boxes (where they are drawn, not the field's element), waits for the system
    /// edit menu and picks its Paste.
    @MainActor
    private func holdAndPaste(_ app: XCUIApplication, _ field: XCUIElement, shot: String) throws {
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)).press(forDuration: 1.0)
        let paste = app.menuItems["Paste"]
        XCTAssertTrue(paste.waitForExistence(timeout: 5), "a hold on the boxes shows the edit menu with Paste\n\(app.debugDescription)")
        shoot(app, shot)
        paste.tap()
    }

    /// iOS asks before an app reads a pasteboard another app (the test runner) wrote, unless the
    /// person pasted with the system's own controls. Neither the app nor SpringBoard may ask.
    @MainActor
    private func assertNoPastePrompt(_ app: XCUIApplication) throws {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for host in [app, springboard] {
            let allow = host.buttons["Allow Paste"]
            if allow.waitForExistence(timeout: 1.5) {
                shoot(app, "paste-prompt")
                XCTFail("iOS asked to Allow Paste: the app read the pasteboard without the person's paste")
                allow.tap()
            }
        }
    }

    @MainActor
    private func waitForValue(_ field: XCUIElement, _ value: String, timeout: TimeInterval = 5) -> Bool {
        let predicate = NSPredicate { object, _ in
            ((object as? XCUIElement)?.value as? String ?? "") == value
        }
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: field)], timeout: timeout) == .completed
    }

    @MainActor
    private func shoot(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
