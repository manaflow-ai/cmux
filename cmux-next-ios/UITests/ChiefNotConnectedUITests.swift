import XCTest

/// Chief with no link to its Mac (Aziz, 2026-12-13: "I should be shown whatever is stored on
/// disk… If nothing on disks exists show a pretty looking content unavailable banner indicating
/// the connection isnt there").
///
/// - The phone keeps the conversation's newest messages: they show, and nothing is said about
///   the connection (`chief-kept-no-mac`).
/// - The phone keeps none of it: the conversation's place says "Not Connected to <Mac>" in the
///   system's content-unavailable look, where the first-load spinner used to turn without end
///   (`chief-not-connected`, `chief-not-connected-unnamed`), with Try Again, which dials the Mac
///   again. It stays clear of the header and the
///   message box with the keyboard up, keeps both lines at the largest text size, and the header's
///   "Connecting…" line stays off while it shows.
///
/// Mock data; each state is attached as a screenshot.
final class ChiefNotConnectedUITests: XCTestCase {
    static let title = "Not Connected to Mac Studio"
    static let message = "Chief runs on your Mac. Open cmux there and this conversation loads when this iPhone connects."

    override func setUp() {
        continueAfterFailure = false
    }

    /// Nothing kept, no Mac connected: the title, the line under it and the message box, with no
    /// spinner. Light and dark.
    @MainActor
    func testNothingKeptSaysNotConnected() {
        for look in ["light", "dark"] {
            let app = launch("chief-not-connected", look: look)
            defer { app.terminate() }
            let title = app.staticTexts[Self.title].firstMatch
            XCTAssertTrue(title.waitForExistence(timeout: 30), "the not-connected title (\(look))\n\(app.debugDescription)")
            XCTAssertTrue(app.staticTexts[Self.message].firstMatch.exists, "the line on what brings the conversation back (\(look))")
            XCTAssertFalse(app.descendants(matching: .any)["conversation.initialLoading"].firstMatch.isHittable,
                           "no spinner with it (\(look))")
            XCTAssertTrue(app.textViews["conversation.composer.text"].firstMatch.exists, "the message box stays (\(look))")
            XCTAssertFalse(app.descendants(matching: .any)["chief.unavailable"].firstMatch.exists, "no toast or bar over it (\(look))")
            XCTAssertFalse(app.staticTexts["Connecting…"].firstMatch.exists, "the header does not say Connecting over it (\(look))")
            XCTAssertTrue(app.buttons["Try Again"].firstMatch.exists, "its one action, Try Again (\(look))\n\(app.debugDescription)")
            pause(1)
            attach(app, "chief-not-connected-\(look)")
        }
    }

    /// With the keyboard up the state stays whole between the header and the message box. The
    /// phone never met this Chief, so Send keeps the draft and says "Not sent" (the screen's alert
    /// from before this state), and the state stays under it.
    @MainActor
    func testKeyboardKeepsItClearAndSendKeepsTheDraft() {
        let app = launch("chief-not-connected")
        defer { app.terminate() }
        let title = app.staticTexts[Self.title].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 30), "the not-connected title\n\(app.debugDescription)")
        let field = app.textViews["conversation.composer.text"].firstMatch
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "the keyboard")
        pause(1)
        attach(app, "chief-not-connected-keyboard")
        let line = app.staticTexts[Self.message].firstMatch
        XCTAssertTrue(title.exists && line.exists, "the state stays with the keyboard up\n\(app.debugDescription)")
        let header = app.buttons["conversation.header.name"].firstMatch
        XCTAssertGreaterThanOrEqual(title.frame.minY, header.frame.maxY, "under the header; title \(title.frame), header \(header.frame)")
        XCTAssertLessThanOrEqual(line.frame.maxY, field.frame.minY, "over the message box; line \(line.frame), box \(field.frame)")

        field.typeText("Are you there?")
        app.buttons["conversation.composer.send"].firstMatch.tap()
        let alert = app.alerts["Not sent"].firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 10), "Send says Not sent\n\(app.debugDescription)")
        pause(1)
        attach(app, "chief-not-connected-send-held")
        alert.buttons["OK"].firstMatch.tap()
        XCTAssertTrue(waitForGone(alert, timeout: 5), "the alert leaves")
        XCTAssertEqual(field.value as? String, "Are you there?", "the draft stays in the message box")
        XCTAssertTrue(title.exists, "the state stays\n\(app.debugDescription)")
    }

    /// Try Again: the state gives way to the conversation's spinner while the try runs, and is back
    /// when it ended without a link (the demo's try fails after 2 s, as with the Mac still away).
    @MainActor
    func testTryAgainShowsTheSpinnerThenTheStateAgain() {
        let app = launch("chief-not-connected")
        defer { app.terminate() }
        let title = app.staticTexts[Self.title].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 30), "the not-connected title\n\(app.debugDescription)")
        let tryAgain = app.buttons["Try Again"].firstMatch
        XCTAssertTrue(tryAgain.waitForExistence(timeout: 5), "Try Again\n\(app.debugDescription)")
        tryAgain.tap()
        XCTAssertTrue(waitForGone(title, timeout: 1.5), "the state leaves while the try runs\n\(app.debugDescription)")
        attach(app, "chief-not-connected-trying")
        XCTAssertTrue(title.waitForExistence(timeout: 10), "the state is back when the try ended without a link\n\(app.debugDescription)")
        XCTAssertTrue(app.buttons["Try Again"].firstMatch.exists, "with Try Again")
        pause(1)
        attach(app, "chief-not-connected-after-try")
    }

    /// A Mac the phone knows no name of: "Your Mac".
    @MainActor
    func testAMacWithNoNameReadsYourMac() {
        let app = launch("chief-not-connected-unnamed")
        defer { app.terminate() }
        XCTAssertTrue(app.staticTexts["Not Connected to Your Mac"].firstMatch.waitForExistence(timeout: 30),
                      "the title without a Mac's name\n\(app.debugDescription)")
        pause(1)
        attach(app, "chief-not-connected-unnamed")
    }

    /// The largest accessibility text size: the title and the line under it both show, inside the
    /// screen's sides and over the message box. (The system's view drops the line when the two do
    /// not fit, so the state's text stops growing at the first accessibility size.)
    @MainActor
    func testLargestTextKeepsBothLines() {
        let app = launch("chief-not-connected", extra: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        defer { app.terminate() }
        let title = app.staticTexts[Self.title].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 30), "the not-connected title\n\(app.debugDescription)")
        pause(1)
        attach(app, "chief-not-connected-largest-text")
        let line = app.staticTexts[Self.message].firstMatch
        XCTAssertTrue(line.exists, "the line under the title\n\(app.debugDescription)")
        let screen = app.windows.firstMatch.frame
        let field = app.textViews["conversation.composer.text"].firstMatch
        let header = app.buttons["conversation.header.name"].firstMatch
        for (name, frame) in [("title", title.frame), ("line", line.frame)] {
            XCTAssertGreaterThanOrEqual(frame.minX, screen.minX, "\(name) inside the leading edge: \(frame)")
            XCTAssertLessThanOrEqual(frame.maxX, screen.maxX, "\(name) inside the trailing edge: \(frame)")
            XCTAssertGreaterThanOrEqual(frame.minY, header.frame.maxY, "\(name) under the header: \(frame), header \(header.frame)")
            XCTAssertLessThanOrEqual(frame.maxY, field.frame.minY, "\(name) over the message box: \(frame), box \(field.frame)")
        }
    }

    /// The phone keeps the conversation's newest messages: they show with no Mac connected, and
    /// nothing says "not connected". Light and dark.
    @MainActor
    func testKeptMessagesShowWithNoMac() {
        for look in ["light", "dark"] {
            let app = launch("chief-kept-no-mac", look: look)
            defer { app.terminate() }
            XCTAssertTrue(app.cells["conversation.message.kept-3"].firstMatch.waitForExistence(timeout: 30),
                          "the kept messages (\(look))\n\(app.debugDescription)")
            XCTAssertTrue(app.cells["conversation.message.kept-0"].firstMatch.exists, "from the first kept one (\(look))")
            XCTAssertFalse(app.staticTexts[Self.title].firstMatch.exists, "nothing says not connected (\(look))")
            XCTAssertFalse(app.descendants(matching: .any)["conversation.unavailable"].firstMatch.exists, "no empty state over them (\(look))")
            XCTAssertFalse(app.descendants(matching: .any)["conversation.initialLoading"].firstMatch.isHittable, "no spinner (\(look))")
            XCTAssertFalse(app.descendants(matching: .any)["chief.unavailable"].firstMatch.exists, "no toast or bar (\(look))")
            pause(1)
            attach(app, "chief-kept-no-mac-\(look)")
        }
    }

    @MainActor
    private func launch(_ demo: String, look: String = "light", extra: [String] = []) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        // Chief's AI sharing was agreed to before, so a send goes out at once.
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                                "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", look, "-cmuxMobile.chief.aiSharingConsent", "YES",
                                "-cmux-mobile-demo", demo]
        app.launchArguments += extra
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    private func waitForGone(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        return XCTWaiter.wait(for: [gone], timeout: timeout) == .completed
    }

    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "settle")], timeout: seconds)
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
